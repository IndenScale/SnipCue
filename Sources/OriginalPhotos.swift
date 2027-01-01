import AppKit
import ImageIO

/// An explicit Chrome/X action. Only public media identifiers leave the Mac.
enum OriginalPhotos {
    enum Failure: Error { case ordinaryPage, unavailable, tooLarge }
    struct Result { let image: CGImage; let count: Int }

    private static func attribute(_ e: AXUIElement, _ name: String) -> AnyObject? {
        var value: CFTypeRef?
        AXUIElementCopyAttributeValue(e, name as CFString, &value)
        return value
    }
    private static func url(_ e: AXUIElement) -> URL? {
        attribute(e, "AXURL") as? URL
    }
    static func original(_ url: URL) -> URL? {
        guard url.scheme == "https", url.host == "pbs.twimg.com",
              url.path.range(of: #"^/media/[a-zA-Z0-9_-]+$"#, options: .regularExpression) != nil,
              let format = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
                .first(where: { $0.name == "format" })?.value,
              ["png","jpg","jpeg","webp"].contains(format) else { return nil }
        return URL(string: "https://pbs.twimg.com\(url.path)?format=\(format)&name=orig")
    }
    private static func photo(_ e: AXUIElement) -> (String, Int)? {
        guard let link = url(e), link.scheme == "https", link.host == "x.com",
              link.path.range(of: #"^/\w+/status/[0-9]+/photo/[1-4]$"#, options: .regularExpression) != nil,
              let index = Int(link.lastPathComponent) else { return nil }
        return (link.pathComponents[3], index)
    }

    // Chrome exposes clipped carousel siblings in the same accessibility group.
    // Stop at the nearest matching group and never merge posts from a feed.
    static func discover(pid: pid_t, point: CGPoint) async throws -> [URL] {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.5)
        if attribute(app, "AXEnhancedUserInterface") as? Bool != true {
            AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        }
        for attempt in 0..<5 {
            try Task.checkCancellation()
            if attempt > 0 { try await Task.sleep(for: .milliseconds(150)) }
            var node: AXUIElement?
            AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &node)
            var ancestors = [AXUIElement]()
            for _ in 0..<32 {
                guard let e = node else { break }
                if attribute(e,"AXRole") as? String == "AXWebArea" {
                    guard url(e)?.host == "x.com", url(e)?.scheme == "https" else { throw Failure.ordinaryPage }
                    // A media URL alone does not identify a static photo.
                    guard let index = ancestors.firstIndex(where: { photo($0) != nil }),
                          let (post, selected) = photo(ancestors[index]),
                          let urls = try? gallery(ancestors[index...], post: post, selected: selected)
                    else { throw Failure.ordinaryPage }
                    return urls
                }
                ancestors.append(e)
                node = attribute(e, "AXParent").map { $0 as! AXUIElement }
            }
        }
        throw Failure.ordinaryPage
    }
    private static func gallery(_ ancestors: ArraySlice<AXUIElement>, post: String, selected: Int) throws -> [URL] {
        var pages = [Int:URL]()
        var links = Set<Int>()
        var budget = 120
        func visit(_ e: AXUIElement, depth: Int, page: Int?) throws {
            guard budget > 0, depth <= 10 else { throw Failure.unavailable }
            budget -= 1
            var number = page
            if let (id, i) = photo(e) {
                guard id == post else { return }
                links.insert(i)
                number = i
            }
            if let number, attribute(e,"AXRole") as? String == "AXImage" {
                guard let src = url(e), let full = original(src) else { throw Failure.unavailable }
                pages[number] = full
                return
            }
            for child in attribute(e,"AXChildren") as? [AXUIElement] ?? [] {
                try visit(child, depth: depth+1, page: number)
            }
        }
        for e in ancestors.prefix(5) {
            try visit(e, depth: 0, page: nil)
            if pages.count > 1 { break }
        }
        guard pages[selected] != nil, pages.keys.max() == pages.count,
              links == Set(pages.keys) else { throw Failure.unavailable }
        return pages.keys.sorted().compactMap { pages[$0] }
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
    static func load(pid: pid_t, point: CGPoint) async throws -> Result {
        let urls = try await discover(pid: pid, point: point)
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 18
        let session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let images = try await withThrowingTaskGroup(of: (Int, CGImage).self) { group in
            for (i, url) in urls.enumerated() {
                group.addTask {
                    let (file, response) = try await session.download(from: url)
                    defer { try? FileManager.default.removeItem(at: file) }
                    guard (response as? HTTPURLResponse)?.statusCode == 200,
                          (try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? Int.max) <= 32_000_000,
                          let src = CGImageSourceCreateWithData(try Data(contentsOf: file) as CFData, nil),
                          let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [String:Any],
                          let w = props[kCGImagePropertyPixelWidth as String] as? Int,
                          let h = props[kCGImagePropertyPixelHeight as String] as? Int,
                          (1...16384).contains(w), (1...16384).contains(h), w*h <= 24_000_000,
                          let image = CGImageSourceCreateImageAtIndex(src, 0, nil) else { throw Failure.unavailable }
                    return (i, image)
                }
            }
            var ordered = [(Int, CGImage)]()
            for try await pair in group { ordered.append(pair) }
            return ordered.sorted { $0.0 < $1.0 }.map { $0.1 }
        }
        try Task.checkCancellation()
        return Result(image: try join(images), count: images.count)
    }

    static func join(_ images: [CGImage]) throws -> CGImage {
        let w = images.reduce(0) { $0 + $1.width }, h = images.map(\.height).max() ?? 0
        guard !images.isEmpty, w*h <= 40_000_000,
              let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w*4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw Failure.tooLarge }
        ctx.clear(CGRect(x:0,y:0,width:w,height:h))
        ctx.interpolationQuality = .none
        ctx.setBlendMode(.copy)
        var x = 0
        for image in images {
            ctx.draw(image, in: CGRect(x:x,y:h-image.height,width:image.width,height:image.height))
            x += image.width
        }
        guard let out = ctx.makeImage() else { throw Failure.unavailable }
        return out
    }
}
