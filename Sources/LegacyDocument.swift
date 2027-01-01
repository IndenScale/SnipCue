import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Decode only persisted content. Opening a v1 document never loads an
/// inference runtime, starts a network request or changes the source file.
struct LegacyDocument: Decodable {
    struct Frame: Decodable {
        struct Entity: Decodable {
            struct Block: Decodable {
                struct Item: Decodable { let label: String; let value: String }
                let title: String
                let text: String
                let items: [Item]
            }
            let name: String
            let summary: String
            let blocks: [Block]
            let questions: [String]
        }
        let title: String
        let summary: String
        let focus: String
        let imagePNG: Data
        let entities: [Entity]
        var transcript: String {
            var paragraphs = [title, summary, focus]
            for entity in entities {
                paragraphs += [entity.name, entity.summary]
                for block in entity.blocks {
                    paragraphs += [block.title, block.text] + block.items.map { $0.label + "  " + $0.value }
                }
                paragraphs += entity.questions
            }
            return paragraphs.filter { !$0.isEmpty }.joined(separator: "\n\n")
        }
    }
    let version: Int
    let frames: [Frame]
    static func read(_ url: URL) throws -> Self {
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? Int.max
        guard size <= 96_000_000 else { throw CocoaError(.fileReadTooLarge) }
        let doc = try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
        guard doc.version == 1, (1...32).contains(doc.frames.count),
              doc.frames.allSatisfy({ frame in
                  guard let src = CGImageSourceCreateWithData(frame.imagePNG as CFData, nil),
                        CGImageSourceGetType(src) as String? == UTType.png.identifier,
                        let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
                        let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int
                  else { return false }
                  return w > 0 && h > 0 && w <= 24_000_000 / h
              }) else { throw CocoaError(.fileReadCorruptFile) }
        return doc
    }
    @MainActor static func window(for url: URL) throws -> NSWindow {
        let doc = try read(url)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 880, height: 540),
                              styleMask: [.titled,.closable,.resizable], backing: .buffered, defer: false)
        window.title = url.lastPathComponent + " · 只读"
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: LegacyReader(doc: doc))
        window.minSize = NSSize(width: 640, height: 400)
        window.center()
        return window
    }
}

private struct LegacyReader: View {
    let doc: LegacyDocument
    private final class Navigation: ObservableObject {
        @Published var index = 0
        @Published var failed = false
    }
    @StateObject private var nav = Navigation()
    var body: some View {
        let frame = doc.frames[nav.index]
        VStack {
            HSplitView {
                if let image = NSImage(data: frame.imagePNG) {
                    Image(nsImage: image).resizable().scaledToFit().frame(minWidth: 280, maxWidth: .infinity, maxHeight: .infinity)
                }
                ScrollView { Text(frame.transcript).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding() }
                    .frame(minWidth: 250)
            }
            Divider()
            HStack {
                Button("上一层") { nav.index -= 1 }.disabled(nav.index == 0)
                Text("\(nav.index + 1) / \(doc.frames.count)").monospacedDigit()
                Button("下一层") { nav.index += 1 }.disabled(nav.index + 1 == doc.frames.count)
                Spacer()
                if nav.failed { Text("导出失败，请换个位置。").foregroundStyle(.red) }
                Button("导出文字") { save(Data(frame.transcript.utf8), type: .plainText) }
                Button("导出原图") { save(frame.imagePNG, type: .png) }
            }.padding(10)
        }
    }
    private func save(_ data: Data, type: UTType) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [type]
        panel.nameFieldStringValue = "SnipCue-\(nav.index + 1)." + (type == .png ? "png" : "txt")
        guard panel.runModal() == .OK, let target = panel.url else { return }
        do { try data.write(to: target, options: .atomic); nav.failed = false } catch { nav.failed = true }
    }
}
