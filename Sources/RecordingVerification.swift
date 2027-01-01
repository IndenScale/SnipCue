import AppKit
import AVFoundation
import SwiftUI
import ScreenCaptureKit

/// Local acceptance harness. The audio check allows only the synthetic
/// fixture process. No mic or access to the user's pasteboard.
@MainActor enum RecordingVerification {
    struct Failure: Error { let message: String }
    static func run(in folder: URL) async -> Bool {
        var checks: [String] = []
        func check(_ condition: Bool, _ name: String) throws {
            if !condition { throw Failure(message: name) }
            checks.append(name)
        }
        func snapshot(_ window: NSWindow, _ name: String) async throws {
            try await Task.sleep(for: .milliseconds(220))
            try await WindowSnapshot.capture(window: window, to: folder.appendingPathComponent(name + ".png"))
        }
        func write(_ error: String? = nil) {
            let data = try? JSONSerialization.data(withJSONObject:
                ["passed": error == nil, "checks": checks, "error": error ?? ""] as [String:Any], options: [.prettyPrinted,.sortedKeys])
            try? data?.write(to: folder.appendingPathComponent("recording.json"), options: .atomic)
            if let error { print(error) }
        }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            guard let screen = NSScreen.main else { throw CaptureError.noDisplay }
            let frame = screen.frame
            let card = NSRect(x: floor(frame.midX)-210, y: floor(frame.midY)-130, width: 420, height: 260)
            func show(_ color: String) async throws {
                try color.write(to: folder.appendingPathComponent("color"), atomically: true, encoding: .utf8)
                for _ in 0..<50 {
                    if (try? String(contentsOf: folder.appendingPathComponent("shown"), encoding: .utf8)) == color {
                        try await Task.sleep(for: .milliseconds(200))
                        return
                    }
                    try await Task.sleep(for: .milliseconds(50))
                }
                throw Failure(message: "Recording fixture unavailable")
            }
            try await show("red")
            let scale = screen.backingScaleFactor
            guard let context = CGContext(data: nil, width: Int(frame.width * scale), height: Int(frame.height * scale),
                bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue), let image = context.makeImage() else { throw CaptureError.noImage }
            let screenData = CapturedScreen(screen: screen, image: image, windows: [])
            let editor = OverlayController(captured: screenData, mode: .area)
            defer { editor.close() }
            func key(_ text: String, _ code: UInt16, _ flags: NSEvent.ModifierFlags = []) {
                editor.canvas.keyDown(with: NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                    windowNumber: editor.panel.windowNumber, context: nil, characters: text,
                    charactersIgnoringModifiers: text, isARepeat: false, keyCode: code)!)
            }
            key("a", 0, .command)
            try check(editor.canvas.selection == editor.canvas.bounds, "command_a_selects_display")
            let box = CGRect(x: card.minX - frame.minX + 50, y: frame.maxY - card.maxY + 40, width: 320, height: 180)
            editor.canvas.selection = box
            var requested: CGRect?
            var quick = false
            editor.onRecord = { requested = $0; quick = $1 }
            key("r", 15, .command)
            try check(requested == nil, "command_r_ignored")
            key("r", 15)
            try check(requested == box && quick, "r_starts_quick_recording")
            key("R", 15, .shift)
            try check(requested == box && !quick, "shift_r_opens_options")
            for (w,h,ow,oh) in [(3840,2160,1920,1080), (2160,3840,1080,1920), (2000,2000,1080,1080), (640,360,640,360)] {
                let bounds = CGRect(x: 0, y: 0, width: w, height: h)
                let region = try RecordingRegion(selection: bounds, screen: bounds, pixels: bounds.size)
                try check(region.output(highQuality: false) == (ow,oh,30) && region.output(highQuality: true) == (w,h,60), "profile_\(w)x\(h)")
            }
            let r4k = try RecordingRegion(selection: CGRect(x: 0, y: 0, width: 3840, height: 2160),
                                          screen: CGRect(x: 0, y: 0, width: 3840, height: 2160),
                                          pixels: CGSize(width: 3840, height: 2160))
            try check(r4k.output(resolution: .p720, compression: .compact) == (1280, 720, 24), "profile_720p_compact")
            try check(r4k.output(resolution: .p1080, compression: .standard) == (1920, 1080, 30), "profile_1080p_standard")
            try check(r4k.output(resolution: .original, compression: .quality) == (3840, 2160, 60), "profile_original_quality")
            var result: RecordedMovie?
            let recorder = try RegionRecordingController(overlay: editor, selection: box) { result = $0 }
            recorder.options = RecordingOptions(microphone: false, systemAudio: false, cursor: false, clicks: false)
            recorder.prepare()
            defer { if recorder.phase != .closed { recorder.cancel() }; result?.remove() }
            func wait(_ expected: RegionRecordingController.Phase) async throws {
                for _ in 0..<160 {
                    if recorder.phase == expected { return }
                    if !recorder.message.isEmpty { throw Failure(message: recorder.message) }
                    try await Task.sleep(for: .milliseconds(100))
                }
                throw Failure(message: "Timed out waiting for \(expected)")
            }
            for dark in [false, true] {
                recorder.controlWindow.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                try await snapshot(recorder.controlWindow, dark ? "prepare-dark" : "prepare-light")
            }
            recorder.begin()
            try await wait(.live)
            try await Task.sleep(for: .milliseconds(300))
            try await snapshot(recorder.controlWindow, "live")
            try await Task.sleep(for: .milliseconds(850))
            recorder.stop(pause: true)
            try await wait(.paused)
            try await show("green")
            try await Task.sleep(for: .milliseconds(1100))
            try await show("blue")
            recorder.begin()
            try await wait(.live)
            try await Task.sleep(for: .milliseconds(1250))
            recorder.stop()
            try await wait(.closed)
            guard let result else { throw Failure(message: "no movie") }
            let asset = AVURLAsset(url: result.url)
            let length = try await asset.load(.duration).seconds
            try check(length > 2 && length < 3.5, "pause_removed")
            let audio = try await asset.loadTracks(withMediaType: .audio)
            try check(audio.isEmpty, "silent_by_default")
            let videoTracks = try await asset.loadTracks(withMediaType: .video)
            try check(videoTracks.count == 1, "one_continuous_video_track")
            let generator = AVAssetImageGenerator(asset: asset)
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
            for (i,t) in [0.4, length - 0.35].enumerated() {
                let bitmap = try await generator.image(at: CMTime(seconds: t, preferredTimescale: 600)).image
                try check(bitmap.width == Int(320 * scale) && bitmap.height == Int(180 * scale), "retina_region_\(i)")
                let rep = NSBitmapImageRep(cgImage: bitmap)
                guard let color = rep.colorAt(x: bitmap.width/2, y: bitmap.height/2)?.usingColorSpace(.sRGB) else { throw CaptureError.noImage }
                print("Measured centre", color.redComponent, color.greenComponent, color.blueComponent)
                let expected = i == 0 ? color.redComponent : color.blueComponent
                let other = max(color.greenComponent, i == 0 ? color.blueComponent : color.redComponent)
                try check(expected > 0.8 && expected - other > 0.4,
                          "captured_fixture_\(i)")
            }
            let board = NSPasteboard.withUniqueName()
            defer { board.releaseGlobally() }
            let controller = RecordingPreviewController(movie: result, board: board, outputRoot: folder.path) {}
            let model = controller.model
            guard let autoURL = NSURL(from: board) as URL? else { throw Failure(message: "No automatic copy") }
            try check(model.saved && autoURL.path.hasPrefix(folder.path + "/") &&
                      FileManager.default.contentsEqual(atPath: autoURL.path, andPath: result.url.path), "automatic_durable_copy")
            controller.showThumbnail(on: screen)
            guard let thumb = controller.thumbnail else { throw Failure(message: "Missing thumbnail") }
            try await snapshot(thumb, "thumbnail")
            try check(!thumb.isKeyWindow && controller.window == nil && !model.frames.isEmpty, "nonactivating_thumbnail")
            // Queue complete gestures on the test window only, without touching the global pointer.
            func gesture(_ window: NSWindow, x: CGFloat, y: CGFloat, dx: CGFloat = 0) async throws {
                let steps = dx == 0 ? 0 : 6
                let now = ProcessInfo.processInfo.systemUptime
                for i in 0...(steps + 1) {
                    let type: NSEvent.EventType = i == 0 ? .leftMouseDown : (i > steps ? .leftMouseUp : .leftMouseDragged)
                    let point = CGPoint(x: x + dx * CGFloat(min(i, steps)) / CGFloat(max(1,steps)), y: y)
                    let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                        timestamp: now + 0.01 * Double(i), windowNumber: window.windowNumber, context: nil,
                        eventNumber: i + 1, clickCount: 1, pressure: i > steps ? 0 : 1)!
                    NSApp.postEvent(event, atStart: false)
                }
                try await Task.sleep(for: .milliseconds(240))
            }
            try await gesture(thumb, x: 110, y: 60)
            guard let preview = controller.window else { throw Failure(message: "Missing editor") }
            try check(controller.thumbnail == nil, "thumbnail_click_opens_editor")
            defer { controller.dismiss() }
            let width = preview.contentLayoutRect.width
            try await gesture(preview, x: 25, y: 74, dx: 72)
            try await gesture(preview, x: width - 25, y: 74, dx: -72)
            try check(model.start > 0.1 && model.end < model.duration - 0.1, "drag_both_handles")
            let requestedLength = model.end - model.start
            let commandC = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: preview.windowNumber,
                context: nil, characters: "c", charactersIgnoringModifiers: "c", isARepeat: false, keyCode: 8)!
            NSApp.sendEvent(commandC)
            try await Task.sleep(for: .milliseconds(120))
            for _ in 0..<100 where model.busy { try await Task.sleep(for: .milliseconds(100)) }
            guard let clip = NSURL(from: board) as URL? else { throw Failure(message: "No clip") }
            let clipLength = try await AVURLAsset(url: clip).load(.duration).seconds
            try check(clip != autoURL && abs(clipLength - requestedLength) < 0.1 &&
                      FileManager.default.contentsEqual(atPath: autoURL.path, andPath: result.url.path), "trim_copy_preserves_original")
            try await snapshot(preview, "trim")
            model.reset()
            model.output()
            try check((NSURL(from: board) as URL?)?.path == autoURL.path, "restore_original")
            try check(RecordingKey(key: 15, modifiers: 0, editing: true) == nil &&
                      RecordingKey(key: 15, modifiers: 0, editing: false) == .finish &&
                      RecordingKey(key: 49, modifiers: 0, editing: false) == .pause &&
                      RecordingKey(key: 53, modifiers: 0, editing: false) == .cancel, "recording_keys")
            let suite = "SnipCue.recording-verification." + UUID().uuidString
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            let settings = Preferences(defaults: defaults)
            for dark in [false, true] {
                preview.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                try await snapshot(preview, dark ? "preview-dark" : "preview-light")
            }
            let settingsWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 680, height: 560),
                styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
            settingsWindow.isReleasedWhenClosed = false
            settingsWindow.titleVisibility = .hidden
            settingsWindow.toolbarStyle = .unified
            let navigation = SettingsNavigation(selection: .general)
            settingsWindow.contentView = NSHostingView(rootView: SettingsView(preferences: settings,
                navigation: navigation, shortcutChanged: {}, showOnboarding: {}))
            settingsWindow.level = .floating
            settingsWindow.center()
            settingsWindow.orderFrontRegardless()
            defer { settingsWindow.close() }
            for dark in [false, true] {
                settingsWindow.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                let suffix = dark ? "-dark" : "-light"
                navigation.selection = .help
                try await snapshot(settingsWindow, "help" + suffix)
                navigation.selection = .capture
                settings.includeOwnWindows = true
                try await snapshot(settingsWindow, "capture" + suffix)
            }
            navigation.selection = .general
            try await checkSelfRecording(settingsWindow, screen: screen, preferences: settings)
            checks.append("settings_light_to_dark_in_recorded_movie")
            settingsWindow.orderOut(nil)
            let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
            let pidText = try String(contentsOf: folder.appendingPathComponent("fixture.pid"), encoding: .utf8)
            guard let pid = Int32(pidText),
                  let app = content.windows.first(where: {
                      $0.owningApplication?.processID == pid && $0.title == "SnipCue Synthetic Recording Fixture"
                  })?.owningApplication,
                  let display = content.displays.first(where: {
                      $0.displayID == (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
                  }) else { throw Failure(message: "No isolated synthetic audio source") }
            let filter = SCContentFilter(display: display, including: [app], exceptingWindows: [])
            let sound = try RecordingSegment(directory: result.directory, filter: filter, region: recorder.region,
                options: RecordingOptions(microphone: false, systemAudio: true, cursor: false, clicks: false))
            var done: Bool?
            sound.ended = { done = $0 }
            try await show("tone")
            try await sound.start()
            try await Task.sleep(for: .milliseconds(1550))
            try await sound.stop()
            try await show("blue")
            for _ in 0..<70 where done == nil { try await Task.sleep(for: .milliseconds(100)) }
            try check(done == true, "isolated_system_audio_capture")
            let toneAsset = AVURLAsset(url: sound.url)
            guard let audioTrack = try await toneAsset.loadTracks(withMediaType: .audio).first else {
                throw Failure(message: "Missing system audio track")
            }
            let reader = try AVAssetReader(asset: toneAsset)
            let output = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false])
            reader.add(output)
            guard reader.startReading() else { throw Failure(message: "Cannot decode system audio") }
            var peak = 0
            while let sample = output.copyNextSampleBuffer(), let block = sample.dataBuffer {
                var pcm = [Int16](repeating: 0, count: block.dataLength / 2)
                guard !pcm.isEmpty, pcm.withUnsafeMutableBytes({ bytes in
                    CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: bytes.count, destination: bytes.baseAddress!)
                }) == noErr else { continue }
                peak = max(peak, pcm.reduce(0) { max($0, abs(Int($1))) })
            }
            try check(peak > 5, "non_silent_synthetic_audio")
            write()
            return true
        } catch { write(String(describing: error)); return false }
    }
    /// Record a subsection entirely inside this synthetic settings window.
    /// A change of theme must actually be visible in the encoded frames.
    private static func checkSelfRecording(_ window: NSWindow, screen: NSScreen, preferences: Preferences) async throws {
        window.appearance = NSAppearance(named: .aqua)
        window.orderFrontRegardless()
        try await Task.sleep(for: .milliseconds(300))
        let original = try await CaptureService.capture(screen: screen, hideOwnWindows: preferences.hideOwnWindows)
        guard original.retainedOwnWindowIDs.contains(CGWindowID(window.windowNumber)) else {
            throw Failure(message: "Settings missing from retained windows")
        }
        let editor = OverlayController(captured: original, mode: .area)
        defer { editor.close() }
        let box = CGRect(x: window.frame.minX - screen.frame.minX + 220,
                         y: screen.frame.maxY - window.frame.maxY + 72, width: 364, height: 312)
        var movie: RecordedMovie?
        let session = try RegionRecordingController(overlay: editor, selection: box) { movie = $0 }
        let visibility = CaptureWindowVisibility()
        visibility.begin(hiding: preferences.hideOwnWindows, windows: [window])
        defer {
            if session.phase != .closed { session.cancel() }
            visibility.restore()
            movie?.remove()
        }
        session.options = RecordingOptions(microphone: false, systemAudio: false, cursor: false, clicks: false)
        session.options.microphone = true
        session.options.systemAudio = true
        session.options.highQuality = true
        session.prepare(quick: true)
        guard !session.options.microphone, !session.options.systemAudio,
              !session.options.highQuality else { throw Failure(message: "Unexpected quick recording options") }
        for _ in 0..<80 where session.phase != .live { try await Task.sleep(for: .milliseconds(100)) }
        guard session.phase == .live && window.isVisible else { throw Failure(message: "Settings unavailable during recording") }
        try await Task.sleep(for: .milliseconds(950))
        window.appearance = NSAppearance(named: .darkAqua)
        try await Task.sleep(for: .milliseconds(1100))
        session.stop()
        for _ in 0..<80 where movie == nil { try await Task.sleep(for: .milliseconds(100)) }
        guard let movie else { throw Failure(message: "Settings movie not finalized") }
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: movie.url))
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        var average: [Double] = []
        for t in [0.42, 1.75] {
            let image = try await generator.image(at: CMTime(seconds: t, preferredTimescale: 600)).image
            guard let rgba = CaptureService.rgba(image) else { throw CaptureError.noImage }
            let values = stride(from: 0, to: rgba.count, by: 4).map { Double(rgba[$0 + 1]) }
            average.append(values.reduce(0, +) / Double(values.count))
        }
        print("Settings movie luminance samples", average)
        guard average[0] > 165, average[1] < 110 else { throw Failure(message: "Window lost in movie") }
    }
}
