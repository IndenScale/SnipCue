import AppKit
import AVFoundation

/// A recording belongs to one stdio connection. No global notification can
/// start, change or retrieve it. Each transition waits for SCRecordingOutput.
@MainActor final class MCPRecording: NSObject {
    enum State: String { case starting, recording, pausing, paused, stopping, finished, failed }
    struct Mark: Codable { let seconds: Double; let label: String }

    let id = UUID()
    private let options: MCPCaptureOptions
    private let source: MCPWindow
    private let rect: CGRect?
    private let directory: URL
    private let settings: RecordingOptions
    private let limit: Int
    private var part: RecordingSegment?
    private var partFinished = false
    private var segments = [URL]()
    private var marks = [Mark]()
    private var duration = 0.0
    private var startTime = 0.0
    private var timer: Task<Void, Never>?
    private var item: NSStatusItem?
    private var failure: String?
    private var result: [String: Any] = [:]
    private(set) var state = State.paused
    var active: Bool { state != .finished && state != .failed }
    func permitsControl(_ window: MCPWindow.Target, in selection: CGRect) -> Bool {
        guard active else { return true }
        let target = MCPWindow.Target(identity: source.identity, frame: source.frame)
        return target.permitsControl(of: window, recordingRect: rect, selection: selection)
    }
    private var uptime: Double { ProcessInfo.processInfo.systemUptime }
    private var elapsed: Double { duration + (state == .recording ? max(0, uptime - startTime) : 0) }

    init(options: MCPCaptureOptions, source: MCPWindow, rect: CGRect?, cursor: Bool, clicks: Bool, limit: Int) throws {
        self.options = options
        self.source = source
        self.rect = rect
        self.limit = limit
        settings = RecordingOptions(microphone: false, systemAudio: false, cursor: cursor, clicks: clicks, highQuality: true)
        directory = try options.createDirectory(id)
        super.init()
    }

    var status: [String: Any] {
        var info: [String: Any] = ["recordingId": id.uuidString, "windowId": source.identity.id,
            "state": state.rawValue, "duration": elapsed, "maxSeconds": limit,
            "width": source.region.width, "height": source.region.height, "audio": false, "marks": marks.count]
        info["error"] = failure
        return info.merging(result) { _, new in new }
    }

    private func showIndicator() {
        let buttonItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item = buttonItem
        buttonItem.button?.title = "⏹ SnipCue"
        buttonItem.button?.contentTintColor = .systemRed
        buttonItem.button?.toolTip = "停止 Agent 录制 · \(source.identity.application)"
        buttonItem.button?.target = self
        buttonItem.button?.action = #selector(userStop)
        timer = Task { [weak self, limit] in
            do { try await Task.sleep(for: .seconds(limit)) } catch { return }
            self?.userStop()
        }
    }

    @objc private func userStop() {
        Task { [weak self] in await self?.finishIfNeeded() }
    }

    private func tearDown() {
        timer?.cancel()
        timer = nil
        if let item { NSStatusBar.system.removeStatusItem(item) }
        item = nil
        part = nil
    }

    private func fail(_ error: Error) {
        guard active else { return }
        state = .failed
        failure = error.localizedDescription
        if let part, !partFinished { Task { try? await part.stop() } }
        tearDown()
        // Preserve finalized segments if assembly failed.
        if segments.isEmpty { try? FileManager.default.removeItem(at: directory) }
        else { result["recoveryDirectory"] = directory.path }
    }

    private func waitFor(_ ready: () -> Bool) async throws {
        let deadline = uptime + 15
        while !ready() {
            if let failure { throw MCPFailure(failure) }
            guard uptime < deadline else { throw RecordingFailure.timeout }
            try await Task.sleep(for: .milliseconds(25))
        }
        if let failure { throw MCPFailure(failure) }
    }

    func begin() async throws {
        guard state == .paused else { throw MCPFailure("当前状态无法开始或继续。") }
        state = .starting
        do {
            let target: MCPWindow
            if segments.isEmpty {
                target = source
                showIndicator()
            } else {
                target = try await MCPWindow.resolve(source.identity.id, rect: rect, options: options)
                guard source.identity == target.identity, source.region.width == target.region.width,
                      source.region.height == target.region.height, source.frame.size == target.frame.size,
                      rect == nil || source.frame == target.frame else {
                    throw MCPFailure("目标窗口或录制范围已改变，请结束当前录制。")
                }
            }
            let current = try RecordingSegment(directory: directory, filter: target.filter, region: target.region,
                                               options: settings, independentWindow: target.independent)
            partFinished = false
            part = current
            current.started = { [weak self, weak current] in
                guard let self, let current, self.part === current, self.state == .starting else { return }
                self.startTime = self.uptime
                self.state = .recording
                self.item?.button?.title = "⏹ SnipCue"
            }
            current.ended = { [weak self, weak current] success in
                guard let self, let current, self.part === current, !self.partFinished else { return }
                self.partFinished = true
                if !success || (self.state != .stopping && self.state != .pausing) {
                    self.fail(RecordingFailure.interrupted)
                }
            }
            Task { [weak self] in
                do { try await current.start() }
                catch { if self?.part === current { self?.fail(error) } }
            }
            try await waitFor { state != .starting }
        } catch {
            if part == nil && !segments.isEmpty && active { state = .paused }
            else { fail(error) }
            throw error
        }
    }

    func mark(_ label: String) throws {
        guard state == .recording, marks.count < 1000 else { throw MCPFailure("只能在录制中标记，最多 1000 个。") }
        marks.append(Mark(seconds: (elapsed * 1000).rounded() / 1000, label: label))
    }

    func stop(pause: Bool = false) async throws {
        if state == .stopping && !pause { try await waitFor { state != .stopping } }
        if state == .finished && !pause { return }
        if let failure { throw MCPFailure(failure) }
        guard state == .recording || (!pause && state == .paused) else { throw MCPFailure("当前状态无法暂停或停止。") }
        state = pause ? .pausing : .stopping
        do {
            if let current = part {
                Task { [weak self] in
                    do { try await current.stop() }
                    catch { if self?.part === current { self?.fail(error) } }
                }
                try await waitFor { partFinished }
                part = nil
                let length = try await AVURLAsset(url: current.url).load(.duration)
                guard length.isNumeric, length.seconds > 0 else { throw RecordingFailure.media }
                duration += length.seconds
                segments.append(current.url)
            }
            if pause {
                state = .paused
                item?.button?.title = "⏸ SnipCue"
                return
            }
            let movie = try await RecordedMovie.assemble(segments, directory: directory)
            let asset = AVURLAsset(url: movie.url)
            let length = try await asset.load(.duration)
            guard length.isNumeric, length.seconds > 0, try await asset.loadTracks(withMediaType: .video).count == 1,
                  try await asset.loadTracks(withMediaType: .audio).isEmpty else { throw RecordingFailure.media }
            let frame = try await AVAssetImageGenerator(asset: asset).image(at: .zero).image
            duration = length.seconds
            let bytes = try movie.url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            result = ["path": movie.url.path, "mimeType": "video/mp4", "bytes": bytes,
                      "width": frame.width, "height": frame.height]
            if !marks.isEmpty {
                let url = directory.appendingPathComponent("marks.json")
                try JSONEncoder().encode(marks).write(to: url, options: .atomic)
                result["marksPath"] = url.path
            }
            state = .finished
            tearDown()
        } catch {
            fail(error)
            throw error
        }
    }

    func finishIfNeeded() async {
        while active {
            switch state {
            case .recording, .paused: try? await stop()
            default: try? await Task.sleep(for: .milliseconds(50))
            }
        }
    }
}
