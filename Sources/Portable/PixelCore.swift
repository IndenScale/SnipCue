import Foundation
import SnipCueCore

/// Top-left origin, integer source pixels. Only this bridge constructs C views.
/// All borrowed pointers expire before their enclosing closure returns.
struct PixelSize: Equatable {
    let width: Int, height: Int
    var rowBytes: Int { width * 4 }
    var byteCount: Int { rowBytes * height }
    var full: ScrollFrameRegion { .init(x: 0, y: 0, width: width, height: height) }

    init?(_ width: Int, _ height: Int) {
        guard width > 0, height > 0, UInt32(exactly: width) != nil, UInt32(exactly: height) != nil,
              width <= Int.max / 4 / height else { return nil }
        self.width = width
        self.height = height
    }
}

struct ScrollFrameRegion: Equatable {
    let x: Int, y: Int, width: Int, height: Int
    var maxX: Int { x + width }
    var maxY: Int { y + height }

    func crop(_ pixels: [UInt8], frameWidth: Int, transpose: Bool = false) -> [UInt8] {
        // Internal crops operate on a validated, tightly packed canvas.
        precondition(frameWidth > 0 && frameWidth <= pixels.count / 4 && pixels.count % (frameWidth * 4) == 0)
        let size = PixelSize(frameWidth, pixels.count / (frameWidth * 4))!
        if !transpose && self == size.full { return pixels }
        return pixels.withUnsafeBufferPointer {
            PixelCore.copy($0, size: size, stride: size.rowBytes, format: .rgba, region: self, transpose: transpose)!
        }
    }
}

enum PixelCore {
    enum Format { case rgba, bgra }
    static var compatible: Bool { sm_abi_version() == SM_ABI_VERSION }

    /// Strip per-row padding and, if needed, swizzle channels in the same pass.
    /// No conversion of colour space, transfer function or alpha representation.
    static func copy(_ data: UnsafeBufferPointer<UInt8>, size: PixelSize, stride: Int,
                     format: Format, region: ScrollFrameRegion, transpose: Bool = false) -> [UInt8]? {
        guard stride >= size.rowBytes, data.count >= size.rowBytes,
              size.height - 1 <= (data.count - size.rowBytes) / stride,
              let crop = PixelSize(region.width, region.height),
              region.x >= 0, region.y >= 0,
              region.x <= size.width - crop.width, region.y <= size.height - crop.height else { return nil }
        let view = SMFrameView(data: data.baseAddress, len: data.count, stride: stride,
            width: UInt32(size.width), height: UInt32(size.height), format: format == .rgba ? SM_RGBA8 : SM_BGRA8)
        let rect = SMPixelRect(x: UInt32(region.x), y: UInt32(region.y), width: UInt32(crop.width), height: UInt32(crop.height))
        let result = [UInt8](unsafeUninitializedCapacity: crop.byteCount) { buffer, written in
            if sm_copy_rgba(view, rect, transpose, buffer.baseAddress, buffer.count) { written = buffer.count }
        }
        return result.isEmpty ? nil : result
    }

    static func mosaic(_ pixels: inout [UInt8], width: Int, height: Int,
                       x: Int, y: Int, w: Int, h: Int, block: Int) -> Bool {
        guard let size = PixelSize(width, height), pixels.count == size.byteCount,
              let left = UInt32(exactly: x), let top = UInt32(exactly: y),
              let area = PixelSize(w, h), let step = UInt32(exactly: block) else { return false }
        return pixels.withUnsafeMutableBufferPointer {
            sm_mosaic_rgba($0.baseAddress, $0.count, UInt32(width), UInt32(height), left, top,
                           UInt32(area.width), UInt32(area.height), step)
        }
    }

    static func save(_ pixels: [UInt8], width: Int, height: Int, path: String, jpeg: Bool, overwrite: Bool) -> Bool {
        guard let size = PixelSize(width, height), pixels.count == size.byteCount, !path.utf8.contains(0) else { return false }
        return path.withCString { name in pixels.withUnsafeBufferPointer { buf in
            sm_save_rgba(name, buf.baseAddress, buf.count, UInt32(width), UInt32(height), jpeg, 90, overwrite)
        }}
    }

    static func uniquePath(directory: String, jpeg: Bool) -> String? {
        guard !directory.utf8.contains(0) else { return nil }
        return directory.withCString { path in
            guard let ptr = sm_unique_path(path, jpeg) else { return nil }
            defer { sm_free_string(ptr) }
            return String(validatingCString: ptr)
        }
    }
}

/// Registration works only on packed RGBA8. The native frame may already
/// have been unlocked by the time we compare it with a historical anchor.
enum ScrollPixels {
    static func transpose(_ pixels: [UInt8], width: Int, height: Int) -> [UInt8] {
        ScrollFrameRegion(x: 0, y: 0, width: width, height: height).crop(pixels, frameWidth: width, transpose: true)
    }

    private static func pair<T>(_ first: [UInt8], _ second: [UInt8], width: Int, height: Int,
                                _ body: (SMFrameView, SMFrameView) -> T) -> T {
        let size = PixelSize(width, height)!
        func view(_ pixels: UnsafeBufferPointer<UInt8>) -> SMFrameView {
            SMFrameView(data: pixels.baseAddress, len: pixels.count, stride: size.rowBytes,
                        width: UInt32(width), height: UInt32(height), format: SM_RGBA8)
        }
        return first.withUnsafeBufferPointer { a in second.withUnsafeBufferPointer { b in body(view(a), view(b)) }}
    }

    static func layout(_ before: [UInt8], _ after: [UInt8], width: Int, height: Int,
                       discover: Bool) -> (horizontal: Bool, region: ScrollFrameRegion)? {
        let result = pair(before, after, width: width, height: height) { sm_scroll_layout($0, $1, discover) }
        guard result.axis == SM_AXIS_VERTICAL || result.axis == SM_AXIS_HORIZONTAL else { return nil }
        return (result.axis == SM_AXIS_HORIZONTAL, region(result.region))
    }

    static func verticalRegion(_ before: [UInt8], _ after: [UInt8], width: Int, height: Int,
                               displacement: Int) -> ScrollFrameRegion {
        let result = pair(before, after, width: width, height: height) { sm_vertical_region($0, $1, Int32(clamping: displacement)) }
        if result.width == 0 { return .init(x: 0, y: 0, width: width, height: height) }
        return region(result)
    }

    private static func region(_ rect: SMPixelRect) -> ScrollFrameRegion {
        .init(x: Int(rect.x), y: Int(rect.y), width: Int(rect.width), height: Int(rect.height))
    }

    static func isResampled(_ before: [UInt8], _ after: [UInt8], width: Int, height: Int) -> Bool {
        pair(before, after, width: width, height: height, sm_scroll_resampled)
    }

    typealias Estimate = SMScrollEstimate
    static func estimate(_ before: [UInt8], _ after: [UInt8], width: Int, height: Int,
                         phase: UnsafeMutablePointer<Int64>?) -> Estimate {
        pair(before, after, width: width, height: height) { a, b in
            sm_estimate_scroll_diagnostics(a.data, a.len, b.data, b.len, a.width, a.height, phase)
        }
    }
}
