import AppKit
import ScreenCaptureKit

// Explicit command-line verification runs the real packaged application's
// OverlayController -> ScrollCapture -> SCStream -> preview path. No synthetic
// events, user files, clipboard operations, or exported user screenshots.
@MainActor enum ScrollAppVerification {
    struct Failure: Error { let message: String }
    // Retain the image actually assigned to the native view. A later scroll or
    // independent oracle screenshot can advance the stream and replace it.
    @MainActor private struct PreviewObservation {
        let image: CGImage?
        let rendered: NSBitmapImageRep?
        let points: CGSize
        let backing: CGSize
        let screenRect: CGRect
        let scale: CGFloat
        let visible: Bool
        let selectionPreserved: Bool
        let tracking: ScrollTrackingState

        init(_ capture: ScrollCapture, selection: CGRect, render: Bool) {
            let view = capture.verificationPreviewView
            let window = view.window
            image = capture.verificationPreviewImage
            points = view.bounds.size
            backing = capture.verificationPreviewBackingSize
            scale = window?.backingScaleFactor ?? 0
            screenRect = window?.convertToScreen(view.convert(view.bounds, to: nil)) ?? .zero
            visible = window?.isVisible == true && !view.isHiddenOrHasHiddenAncestor && view.visibleRect.contains(view.bounds)
            selectionPreserved = capture.selection == selection && capture.overlay.canvas.selection == selection
                && capture.verificationGuideSelection == selection
            tracking = capture.verificationTracking()
            if render, let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                view.cacheDisplay(in: view.bounds, to: bitmap)
                rendered = bitmap
            } else { rendered = nil }
        }

        var measurements: [String: Any] {
            ["viewPoints": [points.width, points.height], "viewAreaPointsSquared": points.width * points.height,
             "viewBackingPixels": [backing.width, backing.height], "viewAreaBackingPixels": backing.width * backing.height,
             "windowBackingScaleFactor": scale, "viewOnScreenPoints": NSStringFromRect(screenRect), "visible": visible,
             "imagePixels": [image?.width ?? 0, image?.height ?? 0], "selectionPreserved": selectionPreserved,
             "trackedCanvasPixels": [tracking.width, tracking.height], "trackedOriginPixels": tracking.origin,
             "trackedHorizontal": tracking.isHorizontal]
        }
    }

    private static func verifyPreview(_ preview: PreviewObservation, export: ([UInt8], Int, Int), screen: CGRect,
                                      record: inout [String: Any]) throws {
        let (source, width, height) = export
        guard let image = preview.image, preview.visible, preview.selectionPreserved, preview.scale > 0,
              screen.insetBy(dx: -1, dy: -1).contains(preview.screenRect), preview.points.width > 0, preview.points.height > 0,
              abs(preview.points.width * preview.scale - preview.backing.width) <= 1,
              abs(preview.points.height * preview.scale - preview.backing.height) <= 1,
              preview.tracking.width == width, preview.tracking.height == height else {
            throw Failure(message: "Native preview is missing, clipped, or detached from the selected canvas")
        }
        let w = image.width, h = image.height
        // The image fills this borderless view. AppKit may snap each window edge
        // to its pixel grid, and the aspect fit may round a dimension once more.
        let requiredWidth = min(CGFloat(width), preview.backing.width)
        let requiredHeight = min(CGFloat(height), preview.backing.height)
        let viewAspectError = abs(preview.backing.width * CGFloat(height) - preview.backing.height * CGFloat(width))
            / CGFloat(max(width, height))
        record["viewAspectErrorPixels"] = viewAspectError
        record["requiredPixelsBeforeRounding"] = [requiredWidth, requiredHeight]
        guard viewAspectError <= 2, w <= width, h <= height, abs(CGFloat(w) - requiredWidth) <= 2,
              abs(CGFloat(h) - requiredHeight) <= 2 else {
            throw Failure(message: "Preview CGImage \(w) × \(h) does not match available source/backing resolution \(requiredWidth) × \(requiredHeight)")
        }
        guard let actual = CaptureService.rgba(image) else { throw Failure(message: "Cannot read preview pixels") }
        if w == width && h == height {
            record["pixelComparison"] = "allPixelsExactRGBA"
            record["comparedPixels"] = w * h
            let equal = actual == source
            record["pixelsMatchExport"] = equal
            guard equal else { throw Failure(message: "Full-resolution preview differs from the frozen export") }
            return
        }
        // Evaluate a grid across BOTH axes, including all four corners. In the
        // integer grid below a destination pixel has width × height area units.
        // This oracle integrates the original RGBA export independently of the
        // tiled sampler, axis transpose and fixed-shell composition used by UI.
        let rows = min(97, h), columns = min(97, w), area = width * height
        var maxError = 0, badPixels = 0
        for row in 0..<rows {
            let y = row * (h - 1) / max(1, rows - 1)
            let top = y * height, bottom = top + height
            for column in 0..<columns {
                let x = column * (w - 1) / max(1, columns - 1)
                let left = x * width, right = left + width
                var sums = [0, 0, 0, 0]
                for sy in (top / h)...((bottom - 1) / h) {
                    let dy = min(bottom, (sy + 1) * h) - max(top, sy * h)
                    for sx in (left / w)...((right - 1) / w) {
                        let dx = min(right, (sx + 1) * w) - max(left, sx * w)
                        let index = (sy * width + sx) * 4
                        for c in 0..<4 { sums[c] += Int(source[index + c]) * dx * dy }
                    }
                }
                var error = 0
                for c in 0..<4 {
                    let expected = (sums[c] + area / 2) / area
                    error = max(error, abs(expected - Int(actual[(y * w + x) * 4 + c])))
                }
                if error > 1 { badPixels += 1 }
                maxError = max(maxError, error)
            }
        }
        record["pixelComparison"] = "areaAveragePremultipliedRGBA"
        record["gridIncludingEdges"] = [columns, rows]
        record["comparedPixels"] = columns * rows
        record["maximumChannelError"] = maxError
        record["pixelsOverOneLevel"] = badPixels
        record["pixelsMatchExport"] = badPixels == 0
        guard badPixels == 0 else { throw Failure(message: "\(badPixels) preview samples differ from the full export's area average (max channel error \(maxError))") }
    }

    private static func verifyRenderedPreview(_ preview: PreviewObservation, record: inout [String: Any]) throws {
        guard let bitmap = preview.rendered, let rendering = bitmap.cgImage, let image = preview.image else {
            throw Failure(message: "Cannot capture the native preview view")
        }
        let w = image.width, h = image.height
        // A one-to-one grid avoids interpolation and subpixel registration.
        // Exclude the two-point blue window border and its antialiasing fringe.
        let inset = Int(ceil(2 * preview.scale)) + 1
        let dx = rendering.width - w, dy = rendering.height - h
        guard abs(CGFloat(dx)) <= preview.scale, abs(CGFloat(dy)) <= preview.scale,
              abs(preview.backing.width - CGFloat(rendering.width)) < 0.01,
              abs(preview.backing.height - CGFloat(rendering.height)) < 0.01,
              w > inset * 2, h > inset * 2 else {
            record["renderedComparison"] = "skippedNonmatchingGridOrBorderOnly"
            return
        }
        // Convert both images to the same RGB space to account for the native
        // bitmap representation's color profile. Preserve top-to-bottom order.
        guard let actual = CaptureService.rgba(rendering), let expected = CaptureService.rgba(image) else {
            throw Failure(message: "Cannot read the native preview rendering")
        }
        let rows = min(257, h - 2 * inset), columns = min(257, w - 2 * inset)
        let offsetX = Int((Double(dx) / 2).rounded()), offsetY = Int((Double(dy) / 2).rounded())
        var bad = 0
        for row in 0..<rows {
            let y = inset + row * (h - 2 * inset - 1) / max(1, rows - 1)
            for col in 0..<columns {
                let x = inset + col * (w - 2 * inset - 1) / max(1, columns - 1)
                let index = (y * w + x) * 4
                let viewIndex = ((y + offsetY) * rendering.width + x + offsetX) * 4
                for channel in 0..<4 where abs(Int(actual[viewIndex + channel]) - Int(expected[index + channel])) > 6 {
                    bad += 1
                }
            }
        }
        let fraction = Double(bad) / Double(columns * rows * 4)
        record["renderedComparison"] = "sameGridInteriorRGBA"
        record["renderedGrid"] = [columns, rows]
        record["renderedBadChannelFraction"] = fraction
        guard fraction < 0.005 else { throw Failure(message: "Native preview rendering differs from its image at one-to-one scale (bad channel fraction \(fraction))") }
    }

    static func run(fixture: String, output: URL) async -> Bool {
        var record: [String: Any] = ["pid": ProcessInfo.processInfo.processIdentifier,
                                     "started": ISO8601DateFormatter().string(from: Date())]
        do {
            let environment = ProcessInfo.processInfo.environment
            let verticalShell = environment["SNIPCUE_VERTICAL_SHELL"] == "1"
            let horizontal = !verticalShell && environment["SNIPCUE_HORIZONTAL"] == "1"
            if verticalShell { record["fixture"] = "nativeVerticalShell" }
            record["axis"] = horizontal ? "horizontal" : "vertical"
            let defaultSteps = [240.0, 220, 200, 160, 120, 80, 40, 0, 40, 80, 120, 180, 240, 300, 360, 420, 360, 300, 240]
            let steps = environment["SNIPCUE_VERIFY_STEPS"].map {
                $0.split(separator: ",").compactMap { Double($0) }
            } ?? defaultSteps
            guard let first = steps.first, steps.count > 1, steps.allSatisfy({ $0.isFinite && $0 >= 0 }) else {
                throw Failure(message: "Invalid verification steps")
            }
            let delay = max(0.02, Double(environment["SNIPCUE_VERIFY_DELAY"] ?? "0.2") ?? 0.2)
            let inset = max(0, Double(environment["SNIPCUE_VERIFY_INSET"] ?? "0") ?? 0)
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
            let offset = output.appendingPathComponent("offset")
            try String(first).write(to: offset, atomically: true, encoding: .utf8)
            let child = Process()
            child.executableURL = URL(fileURLWithPath: fixture)
            child.arguments = ["--document", "--parent", String(ProcessInfo.processInfo.processIdentifier), offset.path]
            try child.run()
            defer { if child.isRunning { child.terminate() } }
            let childPID = child.processIdentifier
            let timeout = DispatchWorkItem { kill(childPID, SIGTERM); exit(124) }
            // Keep the existing 18 seconds for window/stream verification, plus
            // headroom for one throttled preview update and native view readback.
            DispatchQueue.global().asyncAfter(deadline: .now() + 19, execute: timeout)
            defer { timeout.cancel() }
            try await Task.sleep(nanoseconds: 700_000_000)
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let window = content.windows.first(where: { $0.owningApplication?.processID == childPID }),
                  let display = content.displays.first(where: { $0.frame.intersects(window.frame) }),
                  let screen = NSScreen.screens.first(where: { ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == display.displayID }) else {
                throw Failure(message: "Fixture window/display missing")
            }
            let captured = try await CaptureService.capture(screen: screen)
            let controller = OverlayController(captured: captured, mode: .area)
            defer { controller.close() }
            let windowRect = window.frame.offsetBy(dx: -display.frame.minX, dy: -display.frame.minY)
            let selection = windowRect.insetBy(dx: inset, dy: inset)
            controller.canvas.selection = selection
            guard let capture = ScrollCapture(overlay: controller, selection: selection,
                    verificationDirectory: output.appendingPathComponent("diagnostics", isDirectory: true)) else {
                throw Failure(message: "Production ScrollCapture init failed")
            }
            defer { capture.close() }
            for _ in 0..<40 {
                if capture.isReady { break }
                try await Task.sleep(nanoseconds: 50_000_000)
            }
            guard capture.isReady else { throw Failure(message: "No first complete stream frame") }
            let initial = capture.verificationSnapshot()
            let scale = Double(screen.backingScaleFactor)
            let selectedPixels = selection.applying(CGAffineTransform(scaleX: scale, y: scale)).integral
            let sourceRect = selectedPixels.applying(CGAffineTransform(scaleX: 1 / scale, y: 1 / scale))
            let initialPreview = PreviewObservation(capture, selection: selection, render: false)
            let selectionOnScreen = CGRect(x: screen.frame.minX + selection.minX, y: screen.frame.maxY - selection.maxY,
                                           width: selection.width, height: selection.height)
            record["selectionPoints"] = NSStringFromRect(selection)
            record["selectionOnScreenPoints"] = NSStringFromRect(selectionOnScreen)
            record["selectedPixels"] = NSStringFromRect(selectedPixels)
            record["sourceRectPoints"] = NSStringFromRect(capture.verificationSourceRect)
            record["initialPreview"] = initialPreview.measurements
            guard capture.selection == selection, capture.verificationSourceRect == sourceRect,
                  initial.1 == Int(selectedPixels.width), initial.2 == Int(selectedPixels.height) else {
                throw Failure(message: "Capture does not cover the selected rectangle at Retina resolution")
            }
            record["diagnostics"] = capture.verificationDiagnostics.path
            let blue = stride(from: 0, to: initial.0.count, by: 4).filter {
                initial.0[$0] < 90 && initial.0[$0+1] > 65 && initial.0[$0+2] > 190
            }.count
            record["initialBluePixels"] = blue
            record["width"] = initial.1; record["frameHeight"] = initial.2
            if let img = CaptureService.cgImage(initial.0, width: initial.1, height: initial.2),
               let representation = NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:]) {
                try representation.write(to: output.appendingPathComponent("first-frame.png"))
            }
            guard blue < 20 else { throw Failure(message: "Own blue selection overlay entered the captured frame: \(blue) pixels") }
            var low = first, high = first
            var samples: [[String: Any]] = []
            // Independent image oracle: only the fixture window is rendered,
            // never the app's guide/preview. No registration code builds expected.
            let oracleFilter = SCContentFilter(display: display, including: [window])
            let oracleConfig = SCStreamConfiguration()
            oracleConfig.sourceRect = sourceRect
            oracleConfig.width = initial.1; oracleConfig.height = initial.2
            oracleConfig.preservesAspectRatio = false
            oracleConfig.colorSpaceName = CGColorSpace.sRGB
            oracleConfig.showsCursor = false
            // Only the oracle reads fixture geometry, after production capture has
            // started. Rows are top-down and expressed in the selected pixel grid.
            var shellBody: Range<Int>?
            func canvasRegions(body: Range<Int>, height: Int) -> [String: [String: Int]] {
                let footerHeight = initial.2 - body.upperBound
                func region(_ y: Int, _ h: Int) -> [String: Int] {
                    ["x": 0, "y": y, "width": initial.1, "height": h]
                }
                return ["header": region(0, body.lowerBound),
                        "body": region(body.lowerBound, height - body.lowerBound - footerHeight),
                        "footer": region(height - footerHeight, footerHeight)]
            }
            func motionRegion() -> [String: Int] {
                let region = capture.verificationMotionRegion
                return ["x": region.x, "y": region.y, "width": region.width, "height": region.height]
            }
            if verticalShell {
                let initialRegion = motionRegion()
                record["initialMotionRegion"] = initialRegion
                guard initialRegion == ["x": 0, "y": 0, "width": initial.1, "height": initial.2] else {
                    throw Failure(message: "Shell verification did not start with the entire selection")
                }
            }
            func mismatch(_ snapshot: ([UInt8], Int, Int), _ oracle: [UInt8], offset: Int,
                          worstByRegion: inout [String: Double]) throws -> Double {
                let width = initial.1, height = initial.2
                guard oracle.count == width * height * 4, snapshot.0.count == snapshot.1 * snapshot.2 * 4,
                      offset >= 0, horizontal ? (snapshot.2 == height && offset <= snapshot.1 - width)
                                             : (snapshot.1 == width && offset <= snapshot.2 - height) else {
                    throw Failure(message: "Oracle viewport outside canvas at pixel offset \(offset)")
                }
                let channels = verticalShell ? 4 : 3
                var worst = 0.0
                func compare(_ name: String, rows: Range<Int>, dx: Int = 0, dy: Int = 0) {
                    var bad = 0
                    for y in rows { for x in 0..<width {
                        let source = (y * width + x) * 4
                        let target = ((y + dy) * snapshot.1 + x + dx) * 4
                        for channel in 0..<channels {
                            if abs(Int(snapshot.0[target + channel]) - Int(oracle[source + channel])) > 6 { bad += 1 }
                        }
                    }}
                    let fraction = Double(bad) / Double(rows.count * width * channels)
                    worstByRegion[name] = max(worstByRegion[name] ?? 0, fraction)
                    worst = max(worst, fraction)
                }
                if let body = shellBody {
                    compare("header", rows: 0..<body.lowerBound)
                    compare("body", rows: body, dy: offset)
                    compare("footer", rows: body.upperBound..<height, dy: snapshot.2 - height)
                } else {
                    compare("viewport", rows: 0..<height, dx: horizontal ? offset : 0, dy: horizontal ? 0 : offset)
                }
                return worst
            }
            var worstError = 0.0, worstByRegion: [String: Double] = [:]
            for requested in steps {
                try String(requested).write(to: offset, atomically: true, encoding: .utf8)
                let ack = URL(fileURLWithPath: offset.path + ".ack.json")
                var acknowledged = false
                var position = requested
                for _ in 0..<30 {
                    if let data = try? Data(contentsOf: ack),
                       let value = try? JSONSerialization.jsonObject(with: data) as? [String: Double],
                       let request = value["requested"], abs(request - requested) < 0.001,
                       let displayed = value["displayed"] {
                        if verticalShell && shellBody == nil {
                            guard let top = value["shellBodyMinY"], let bottom = value["shellBodyMaxY"],
                                  top.isFinite, bottom.isFinite, top >= 0, bottom <= windowRect.height, top < bottom else {
                                throw Failure(message: "Fixture did not report its vertical shell layout")
                            }
                            let cropY = sourceRect.minY - windowRect.minY
                            let start = Int(((top - cropY) * scale).rounded())
                            let end = Int(((bottom - cropY) * scale).rounded())
                            guard 0 < start, start < end, end < initial.2 else {
                                throw Failure(message: "Selection must include the header, body and footer for the shell oracle")
                            }
                            shellBody = start..<end
                            record["oracleFrameRegions"] = canvasRegions(body: start..<end, height: initial.2)
                        }
                        position = displayed
                        acknowledged = true; break
                    }
                    try await Task.sleep(nanoseconds: 30_000_000)
                }
                guard acknowledged else { throw Failure(message: "Fixture did not confirm displayed offset \(requested)") }
                try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                low = min(low, position); high = max(high, position)
                let snapshot = capture.verificationSnapshot()
                let length = horizontal ? snapshot.1 : snapshot.2
                let expected = (horizontal ? initial.1 : initial.2) + Int((Double(high-low)*scale).rounded())
                let tracking = capture.verificationTracking()
                let expectedPosition = Int(((position-first)*scale).rounded())
                samples.append(["position": position, "requested": requested, "length": length, "width": snapshot.1, "height": snapshot.2, "expected": expected,
                                "tracked_position": tracking.position, "frames": tracking.frames])
                record["samples"] = samples
                if verticalShell { record["detectedMotionRegion"] = motionRegion() }
                guard length == expected && tracking.position == expectedPosition else {
                    let image = try await SCScreenshotManager.captureImage(contentFilter: oracleFilter, configuration: oracleConfig)
                    if let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) {
                        try png.write(to: output.appendingPathComponent("position-oracle.png"))
                    }
                    if let image = CaptureService.cgImage(snapshot.0, width: snapshot.1, height: snapshot.2),
                       let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) {
                        try png.write(to: output.appendingPathComponent("position-canvas.png"))
                    }
                    throw Failure(message: "Position \(position): got length \(length)/position \(tracking.position), expected \(expected)/\(expectedPosition)")
                }
                let oracleImage = try await SCScreenshotManager.captureImage(contentFilter: oracleFilter, configuration: oracleConfig)
                guard let oracle = CaptureService.rgba(oracleImage) else { throw Failure(message: "Oracle image conversion failed") }
                let error = try mismatch(snapshot, oracle, offset: Int(((position - low) * scale).rounded()),
                                         worstByRegion: &worstByRegion)
                if verticalShell { record["worstMismatchFractionByRegion"] = worstByRegion }
                worstError = max(worstError, error)
                record["worstPixelMismatchFraction"] = worstError
                guard error < 0.005 else {
                    if let png = NSBitmapImageRep(cgImage: oracleImage).representation(using: .png, properties: [:]) {
                        try png.write(to: output.appendingPathComponent("oracle-failure.png"))
                    }
                    throw Failure(message: "Pixel oracle failed at \(position): \(error)")
                }
            }
            // While the fixture is still parked, let the 150 ms preview throttle
            // publish the last growth before freezing image, view and export.
            try await Task.sleep(for: .milliseconds(200))
            let finalPreview = PreviewObservation(capture, selection: selection, render: true)
            let result = capture.verificationSnapshot()
            record["finalPreview"] = finalPreview.measurements
            record["exportPixels"] = [result.1, result.2]
            if let img = CaptureService.cgImage(result.0, width: result.1, height: result.2),
               let representation = NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:]) {
                try representation.write(to: output.appendingPathComponent("result.png"))
            }
            // Freeze the completed canvas, then independently scan the fixture
            // across its full range. Stable refresh during the test must not hide
            // seams left elsewhere by intermediate animation frames.
            let scanExtent = shellBody?.count ?? (horizontal ? initial.1 : initial.2)
            let scanStep = shellBody == nil ? max(1, Double(scanExtent) / scale / 2)
                                            : Double(max(1, scanExtent / 2)) / scale
            var checks = Array(stride(from: low, through: high, by: scanStep))
            if checks.last != high { checks.append(high) }
            var finalWorstError = 0.0, finalWorstByRegion: [String: Double] = [:]
            var coveredBodyRows = 0
            if let body = shellBody { record["oracleCanvasRegions"] = canvasRegions(body: body, height: result.2) }
            for position in checks {
                try String(position).write(to: offset, atomically: true, encoding: .utf8)
                var ready = false
                for _ in 0..<30 {
                    if let data = try? Data(contentsOf: URL(fileURLWithPath: offset.path + ".ack.json")),
                       let value = try? JSONSerialization.jsonObject(with: data) as? [String: Double],
                       let request = value["requested"], abs(request - position) < 0.001,
                       let displayed = value["displayed"], abs(displayed - position) < 0.001 {
                        ready = true; break
                    }
                    try await Task.sleep(nanoseconds: 30_000_000)
                }
                guard ready else { throw Failure(message: "Final oracle position not displayed: \(position)") }
                // The native fixture acknowledges draw() on the main thread. Let
                // WindowServer present that drawing before sampling its window.
                if verticalShell { try await Task.sleep(for: .milliseconds(50)) }
                let image = try await SCScreenshotManager.captureImage(contentFilter: oracleFilter, configuration: oracleConfig)
                guard let oracle = CaptureService.rgba(image) else { throw Failure(message: "Final oracle conversion failed") }
                let pixelOffset = Int(((position - low) * scale).rounded())
                let error = try mismatch(result, oracle, offset: pixelOffset, worstByRegion: &finalWorstByRegion)
                finalWorstError = max(finalWorstError, error)
                if let body = shellBody {
                    record["finalMismatchFractionByRegion"] = finalWorstByRegion
                    guard pixelOffset <= coveredBodyRows else { throw Failure(message: "Gap in frozen shell oracle coverage") }
                    coveredBodyRows = max(coveredBodyRows, pixelOffset + body.count)
                    record["finalOracleBodyRowsChecked"] = coveredBodyRows
                }
                record["finalCanvasMismatchFraction"] = finalWorstError
                guard finalWorstError < 0.005 else {
                    throw Failure(message: "Frozen final canvas differs at \(position): \(finalWorstError)")
                }
            }
            if let body = shellBody {
                let checkedRows = initial.2 - body.count + coveredBodyRows
                record["finalOracleRowsChecked"] = checkedRows
                guard checkedRows == result.2 else { throw Failure(message: "Frozen shell oracle missed output rows") }
            }
            record["finalOracleViewports"] = checks.count
            // The fixture has a 20 second lifetime. All desktop sampling is now
            // complete. Pixel analysis and PNG encoding use only frozen values.
            timeout.cancel()
            capture.close()
            var initialMetrics = initialPreview.measurements, finalMetrics = finalPreview.measurements
            defer {
                record["initialPreview"] = initialMetrics
                record["finalPreview"] = finalMetrics
            }
            if let bitmap = finalPreview.rendered, let png = bitmap.representation(using: .png, properties: [:]) {
                try png.write(to: output.appendingPathComponent("preview-view.png"))
                finalMetrics["renderedViewPNG"] = "preview-view.png"
                finalMetrics["renderedViewPixels"] = [bitmap.pixelsWide, bitmap.pixelsHigh]
            }
            if let image = finalPreview.image,
               let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) {
                try png.write(to: output.appendingPathComponent("preview-image.png"))
                finalMetrics["imagePNG"] = "preview-image.png"
            }
            // Check the first native presentation against the layout contract so
            // a tiny panel with a matching tiny image cannot pass the density test.
            var layout = ScrollPreviewLayout(screen: screen.frame, selection: selectionOnScreen)
            let firstFrame = layout.frame(imageWidth: initial.1, imageHeight: initial.2, origin: 0, initialHeight: initial.2)
            let actualFrame = initialPreview.screenRect
            initialMetrics["layoutFramePoints"] = NSStringFromRect(firstFrame)
            guard abs(firstFrame.minX - actualFrame.minX) <= 1, abs(firstFrame.minY - actualFrame.minY) <= 1,
                  abs(firstFrame.width - actualFrame.width) <= 1, abs(firstFrame.height - actualFrame.height) <= 1 else {
                throw Failure(message: "First visible preview does not occupy the selected layout frame")
            }
            try verifyPreview(initialPreview, export: initial, screen: screen.frame, record: &initialMetrics)
            let growth = Int(((high - low) * scale).rounded())
            let origin = Int(((low - first) * scale).rounded())
            let expectedWidth = initial.1 + (horizontal ? growth : 0), expectedHeight = initial.2 + (horizontal ? 0 : growth)
            finalMetrics["expectedCanvasPixels"] = [expectedWidth, expectedHeight]
            finalMetrics["expectedOriginPixels"] = origin
            guard result.1 == expectedWidth, result.2 == expectedHeight, finalPreview.tracking.origin == origin,
                  growth == 0 || finalPreview.tracking.isHorizontal == horizontal else {
                throw Failure(message: "Native preview did not cover the selected viewport and the entire fixture traversal on the expected axis")
            }
            try verifyPreview(finalPreview, export: result, screen: screen.frame, record: &finalMetrics)
            try verifyRenderedPreview(finalPreview, record: &finalMetrics)
            record["passed"] = true
        } catch {
            record["passed"] = false
            record["error"] = String(describing: error)
        }
        if let data = try? JSONSerialization.data(withJSONObject: record, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: output.appendingPathComponent("result.json"))
            FileHandle.standardError.write(data)
        }
        return record["passed"] as? Bool == true
    }
}
