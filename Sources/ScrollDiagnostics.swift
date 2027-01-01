import Foundation

/// Local, bounded diagnostics for one scroll-capture session. Pixels are opt-in.
/// A supplied directory is the exact session directory (useful for test fixtures).
final class ScrollDiagnostics: ScrollObserver, @unchecked Sendable {
    let directory: URL
    let recordPixels: Bool
    let initializationError: String?

    private static let markerName = ".snipcue-scroll-diagnostics"
    private static let markerContents = Data("SnipCue.ScrollDiagnostics.v1\n".utf8)
    private static let retentionLock = NSLock()
    private static let maxLogBytes = 4 * 1024 * 1024
    private static let summaryReserve = 1024
    private static let maxRecordBytes = 32 * 1024
    private static let maxPendingRecords = 128
    private static let maxFrames = 8
    private static let maxFrameBytes = 64 * 1024 * 1024

    private let queue = DispatchQueue(label: "com.snipcue.scroll-diagnostics", qos: .utility)
    private let queueKey = DispatchSpecificKey<UInt8>()
    private let lock = NSLock()
    private let processID = ProcessInfo.processInfo.processIdentifier
    private let startedUptime = ProcessInfo.processInfo.systemUptime
    private let startedAt = ISO8601DateFormatter().string(from: Date())
    private let handle: FileHandle?
    // All counters are protected by lock; file operations run only on queue.
    private var reservedLogBytes = 0
    private var pendingRecords = 0
    private var droppedRecords = 0
    private var acceptedFrames = 0
    private var droppedFrames = 0
    private var framePending = false
    private var writeFailed = false

    init(width: Int, height: Int, directory: URL? = nil, recordPixels: Bool = false) {
        self.recordPixels = recordPixels
        let fm = FileManager.default
        let base = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/SnipCue", isDirectory: true)
        let sessionName = "scroll-\(startedAt.replacingOccurrences(of: ":", with: "-"))-\(UUID().uuidString)"
        self.directory = directory ?? base.appendingPathComponent(sessionName, isDirectory: true)
        var openedHandle: FileHandle?
        var openingError: String?
        Self.retentionLock.lock()
        do {
            try fm.createDirectory(at: self.directory, withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
            let logURL = self.directory.appendingPathComponent("session.jsonl")
            // Do not silently overwrite another session or a caller's existing file.
            guard !fm.fileExists(atPath: logURL.path) else {
                throw CocoaError(.fileWriteFileExists)
            }
            guard fm.createFile(atPath: logURL.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
                throw CocoaError(.fileWriteUnknown)
            }
            openedHandle = try FileHandle(forWritingTo: logURL)
            try Self.markerContents.write(to: self.directory.appendingPathComponent(Self.markerName), options: .atomic)
            if directory == nil { Self.pruneSessions(in: base, preserving: self.directory) }
        } catch {
            openingError = String(describing: error)
            try? openedHandle?.close()
            openedHandle = nil
        }
        Self.retentionLock.unlock()
        handle = openedHandle
        initializationError = openingError
        queue.setSpecific(key: queueKey, value: 1)
        record("session_started", ["width": width, "height": height, "record_pixels": recordPixels,
                                   "max_pixel_frames": Self.maxFrames, "max_log_bytes": Self.maxLogBytes])
    }

    deinit {
        // Queued writes retain the session until they finish. Never synchronously
        // dispatch back onto queue when the last release happens in a write block.
        if DispatchQueue.getSpecific(key: queueKey) != nil {
            try? handle?.close()
        } else {
            queue.sync { try? handle?.close() }
        }
    }

    func record(_ event: String, _ fields: [String: Any] = [:]) {
        guard handle != nil else { return }
        let data = encodedRecord(event, fields)
        lock.lock()
        guard let data, data.count <= Self.maxRecordBytes,
              !writeFailed, pendingRecords < Self.maxPendingRecords,
              reservedLogBytes + data.count <= Self.maxLogBytes - Self.summaryReserve else {
            droppedRecords += 1
            lock.unlock()
            return
        }
        reservedLogBytes += data.count
        pendingRecords += 1
        // Enqueue under lock so reservations and writes have the same ordering.
        if DispatchQueue.getSpecific(key: queueKey) != nil {
            lock.unlock()
            write(data)
            finishRecord()
        } else {
            queue.async { [self] in
                write(data)
                finishRecord()
            }
            lock.unlock()
        }
    }

    /// Writes at most eight tightly packed RGBA8 frames, with only one frame in
    /// flight. The array is retained rather than copied on the capture thread.
    /// session.jsonl provides each file's dimensions, pixel format, and label.
    func captureFrame(_ rgba: [UInt8], label: String, width: Int, height: Int) {
        guard recordPixels, handle != nil else { return }
        let (pixels, pixelOverflow) = width.multipliedReportingOverflow(by: height)
        let (bytes, byteOverflow) = pixels.multipliedReportingOverflow(by: 4)
        guard width > 0, height > 0, !pixelOverflow, !byteOverflow,
              bytes == rgba.count, bytes <= Self.maxFrameBytes else {
            record("frame_rejected", ["label": String(label.prefix(256)), "width": width,
                                      "height": height, "bytes": rgba.count, "reason": "invalid_dimensions_or_size"])
            return
        }
        lock.lock()
        guard !writeFailed, !framePending, acceptedFrames < Self.maxFrames else {
            droppedFrames += 1
            lock.unlock()
            return
        }
        acceptedFrames += 1
        let index = acceptedFrames
        framePending = true
        queue.async { [self] in
            defer {
                lock.lock()
                framePending = false
                lock.unlock()
            }
            // User labels cannot become paths or escape the session directory.
            let filename = String(format: "frame-%02d.rgba", index)
            let url = directory.appendingPathComponent(filename)
            do {
                try Data(rgba).write(to: url, options: .atomic)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
                record("frame_saved", ["file": filename, "label": String(label.prefix(256)),
                                       "width": width, "height": height, "bytes": bytes,
                                       "pixel_format": "RGBA8", "row_bytes": width * 4])
            } catch {
                record("frame_write_failed", ["file": filename, "error": String(describing: error)])
            }
        }
        lock.unlock()
    }

    /// Call at session end or in tests, not on the live capture callback.
    /// Also reports dropped events even when the normal log budget is exhausted.
    func flush() {
        let finish = { [self] in
            lock.lock()
            let summary: [String: Any] = ["dropped_records": droppedRecords,
                                          "accepted_frames": acceptedFrames,
                                          "dropped_frames": droppedFrames,
                                          "write_failed": writeFailed]
            lock.unlock()
            if let data = encodedRecord("diagnostics_summary", summary) {
                lock.lock()
                let mayWrite = !writeFailed && reservedLogBytes + data.count <= Self.maxLogBytes
                if mayWrite { reservedLogBytes += data.count }
                lock.unlock()
                if mayWrite { write(data) }
            }
            try? handle?.synchronize()
        }
        if DispatchQueue.getSpecific(key: queueKey) != nil { finish() }
        else { queue.sync(execute: finish) }
    }

    private func encodedRecord(_ event: String, _ fields: [String: Any]) -> Data? {
        let uptime = ProcessInfo.processInfo.systemUptime
        var payload = fields
        if !JSONSerialization.isValidJSONObject(payload) {
            payload = ["invalid_fields": String(String(describing: fields).prefix(2048))]
        }
        // Reserved identity/timing fields cannot be shadowed by caller fields.
        payload["event"] = String(event.prefix(256))
        payload["pid"] = processID
        payload["started_at"] = startedAt
        payload["monotonic_seconds"] = uptime
        payload["elapsed_ms"] = (uptime - startedUptime) * 1000
        payload["timestamp"] = Date().timeIntervalSince1970
        guard var data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) else { return nil }
        data.append(0x0A)
        return data
    }

    private func write(_ data: Data) {
        do { try handle?.write(contentsOf: data) }
        catch {
            lock.lock()
            writeFailed = true
            lock.unlock()
        }
    }

    private func finishRecord() {
        lock.lock()
        pendingRecords -= 1
        lock.unlock()
    }

    /// Only remove directories with our exact marker; unrelated logs are untouched.
    private static func pruneSessions(in base: URL, preserving current: URL) {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.isDirectoryKey, .creationDateKey]
        let entries = (try? fm.contentsOfDirectory(at: base, includingPropertiesForKeys: keys)) ?? []
        let owned = entries.compactMap { url -> (URL, Date)? in
            guard url.lastPathComponent.hasPrefix("scroll-"), url != current,
                  let values = try? url.resourceValues(forKeys: Set(keys)), values.isDirectory == true,
                  (try? Data(contentsOf: url.appendingPathComponent(markerName))) == markerContents else { return nil }
            return (url, values.creationDate ?? .distantPast)
        }.sorted { $0.1 > $1.1 }
        for (url, _) in owned.dropFirst(4) { try? fm.removeItem(at: url) }
    }
}
