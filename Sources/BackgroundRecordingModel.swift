import Foundation
import Darwin

enum BackgroundRecordingPreset: String, Codable, CaseIterable {
    case meetingArchive
    case standardMotion

    var title: String {
        switch self {
        case .meetingArchive: "会议归档"
        case .standardMotion: "标准动态"
        }
    }

    var summary: String {
        switch self {
        case .meetingArchive: "HEVC · 4 fps · 约 225 MB/小时"
        case .standardMotion: "HEVC · 15 fps · 约 570 MB/小时"
        }
    }

    var fps: Int32 {
        switch self {
        case .meetingArchive: 4
        case .standardMotion: 15
        }
    }

    var videoBitrate: Int {
        switch self {
        case .meetingArchive: 450_000
        case .standardMotion: 1_200_000
        }
    }

    var audioBitrate: Int { 64_000 }
    var maxLongEdge: Int { 1920 }
    var maxShortEdge: Int { 1080 }
}

struct BackgroundRecordingOptions: Codable, Equatable {
    var preset: BackgroundRecordingPreset = .meetingArchive
    var captureAppAudio: Bool = true
    var microphone: Bool = false
    var segmentSeconds: Int = 1800
    var silenceAlertMinutes: Int = 5

    static let allowedSegmentMinutes = [15, 30, 60]
    static let allowedSilenceMinutes = [0, 3, 5, 10]

    static func load(_ defaults: UserDefaults = .standard) -> Self {
        var opts = Self()
        if let raw = defaults.string(forKey: "bgRecord.preset"),
           let preset = BackgroundRecordingPreset(rawValue: raw) {
            opts.preset = preset
        }
        if defaults.object(forKey: "bgRecord.appAudio") != nil {
            opts.captureAppAudio = defaults.bool(forKey: "bgRecord.appAudio")
        }
        if defaults.object(forKey: "bgRecord.mic") != nil {
            opts.microphone = defaults.bool(forKey: "bgRecord.mic")
        }
        let seg = defaults.integer(forKey: "bgRecord.segmentSeconds")
        if seg >= 60 && seg <= 7200 { opts.segmentSeconds = seg }
        if defaults.object(forKey: "bgRecord.silenceAlertMinutes") != nil {
            opts.silenceAlertMinutes = max(0, min(60, defaults.integer(forKey: "bgRecord.silenceAlertMinutes")))
        }
        return opts
    }

    func store(_ defaults: UserDefaults = .standard) {
        defaults.set(preset.rawValue, forKey: "bgRecord.preset")
        defaults.set(captureAppAudio, forKey: "bgRecord.appAudio")
        defaults.set(microphone, forKey: "bgRecord.mic")
        defaults.set(segmentSeconds, forKey: "bgRecord.segmentSeconds")
        defaults.set(silenceAlertMinutes, forKey: "bgRecord.silenceAlertMinutes")
    }
}

struct BackgroundTargetWindow: Codable, Equatable {
    var windowID: UInt32
    var pid: Int32
    var bundleID: String
    var appName: String
    var title: String
    var width: Int
    var height: Int
}

struct BackgroundSegmentInfo: Codable, Equatable {
    var index: Int
    var filename: String
    var path: String
    var startedAt: String
    var endedAt: String?
    var offsetSeconds: Double
    var durationSeconds: Double
    var byteSize: Int64
    var width: Int
    var height: Int
    var fps: Int
    var videoCodec: String
    var videoBitrateKbps: Int
    var audioBitrateKbps: Int
    var status: String
}

struct BackgroundAudioTrackInfo: Codable, Equatable {
    var trackIndex: Int
    var source: String
    var codec: String
    var sampleRate: Int
    var channels: Int
    var bitrateKbps: Int
}

struct BackgroundBookmark: Codable, Equatable {
    var t: Double
    var wallTime: String
    var label: String
    var segmentIndex: Int
}

struct BackgroundEvent: Codable, Equatable {
    var t: Double
    var wallTime: String
    var kind: String
    var message: String
    var details: [String: String]?
}

struct AudioActivityBucket: Codable, Equatable {
    var t: Double
    var peak: Double
    var active: Bool
}

enum BackgroundVideoState: String, Codable {
    case streaming, windowSnapshot, unavailable
}

struct BackgroundSessionMetadata: Codable {
    var schemaVersion: Int = 1
    var sessionId: String
    var state: String
    var directory: String
    var startedAt: String
    var updatedAt: String
    var endedAt: String?
    var durationSeconds: Double
    var totalBytes: Int64
    var stopReason: String?
    var target: BackgroundTargetWindow
    var options: BackgroundRecordingOptions
    var audioTracks: [BackgroundAudioTrackInfo]
    var segments: [BackgroundSegmentInfo]
    var bookmarks: [BackgroundBookmark]
    var events: [BackgroundEvent]
    var audioActivity: [AudioActivityBucket]
    var pendingAlerts: [BackgroundEvent]
    var videoState: BackgroundVideoState?
}

struct ActiveBackgroundPointer: Codable {
    var sessionId: String
    var pid: Int32
    var directory: String
    var sessionJsonPath: String
    var state: String
    var updatedAt: String
}

struct BackgroundSessionSummary: Codable {
    var sessionId: String
    var state: String
    var appName: String
    var bundleID: String
    var windowTitle: String
    var startedAt: String
    var endedAt: String?
    var durationSeconds: Double
    var segmentCount: Int
    var totalBytes: Int64
    var bookmarkCount: Int
    var pendingAlertCount: Int
    var directory: String
    var sessionJsonPath: String
}

/// active.json is replaced atomically, so its inode cannot also be the lock.
/// A process exit releases the lock even if no disconnect message was received.
final class BackgroundRecordingLease {
    private let fd: Int32

    init(baseDirectory: String?) throws {
        let root = BackgroundRecordingStorage.meetingsRoot(baseDirectory: baseDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let lock = root.appendingPathComponent(".active.lock")
        fd = open(lock.path, O_CREAT | O_RDWR | O_EXLOCK | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else {
            if errno == EWOULDBLOCK { throw BackgroundRecordingError.alreadyRecording }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    deinit { close(fd) }
}

enum BackgroundRecordingStorage {
    static func iso8601(_ date: Date = Date()) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = .current
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }

    static func meetingsRoot(baseDirectory: String? = nil) -> URL {
        let root = baseDirectory ?? UserDefaults.standard.string(forKey: "saveDirectory") ?? CaptureStorage.defaultDirectory
        return URL(fileURLWithPath: (root as NSString).expandingTildeInPath, isDirectory: true)
            .appendingPathComponent("Meetings", isDirectory: true)
    }

    static func activePointerURL(baseDirectory: String? = nil) -> URL {
        meetingsRoot(baseDirectory: baseDirectory).appendingPathComponent("active.json")
    }

    static func createSessionDirectory(appName: String, sessionId: String, baseDirectory: String? = nil, date: Date = Date()) throws -> URL {
        let root = meetingsRoot(baseDirectory: baseDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd_HHmmss"
        let cleanApp = sanitizeName(appName)
        let shortId = String(sessionId.prefix(8)).lowercased()
        let folder = "\(formatter.string(from: date))_\(cleanApp)_\(shortId)"
        let url = root.appendingPathComponent(folder, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        return url
    }

    static func sanitizeName(_ raw: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let cleaned = raw.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }
        let collapsed = String(cleaned).trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        return collapsed.isEmpty ? "Meeting" : String(collapsed.prefix(32))
    }

    static func writeJSON<T: Encodable>(_ value: T, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(value).write(to: url, options: .atomic)
    }

    static func readSession(at url: URL) -> BackgroundSessionMetadata? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(BackgroundSessionMetadata.self, from: data)
    }

    static func readActivePointer(baseDirectory: String? = nil) -> ActiveBackgroundPointer? {
        let url = activePointerURL(baseDirectory: baseDirectory)
        guard let data = try? Data(contentsOf: url),
              let pointer = try? JSONDecoder().decode(ActiveBackgroundPointer.self, from: data) else { return nil }
        // Readers must not unlink a new owner's pointer after observing a stale PID.
        guard pointer.pid > 0, kill(pointer.pid, 0) == 0 || errno == EPERM else { return nil }
        return pointer
    }

    static func clearActivePointer(sessionId: String, baseDirectory: String? = nil) {
        let url = activePointerURL(baseDirectory: baseDirectory)
        if let current = readActivePointer(baseDirectory: baseDirectory), current.sessionId == sessionId {
            try? FileManager.default.removeItem(at: url)
        }
    }

    static func listSessions(baseDirectory: String? = nil, limit: Int = 50) -> [BackgroundSessionSummary] {
        let root = meetingsRoot(baseDirectory: baseDirectory)
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        let activePointer = readActivePointer(baseDirectory: baseDirectory)
        var results: [BackgroundSessionSummary] = []
        for entry in entries {
            let metaURL = entry.appendingPathComponent("session.json")
            guard var meta = readSession(at: metaURL) else { continue }
            if (meta.state == "recording" || meta.state == "paused") && activePointer?.sessionId != meta.sessionId {
                meta.state = "interrupted"
            }
            results.append(BackgroundSessionSummary(
                sessionId: meta.sessionId,
                state: meta.state,
                appName: meta.target.appName,
                bundleID: meta.target.bundleID,
                windowTitle: meta.target.title,
                startedAt: meta.startedAt,
                endedAt: meta.endedAt,
                durationSeconds: meta.durationSeconds,
                segmentCount: meta.segments.count,
                totalBytes: meta.totalBytes,
                bookmarkCount: meta.bookmarks.count,
                pendingAlertCount: meta.pendingAlerts.count,
                directory: meta.directory,
                sessionJsonPath: metaURL.path
            ))
        }
        results.sort { $0.startedAt > $1.startedAt }
        return Array(results.prefix(max(1, limit)))
    }

    static func findSession(sessionId: String? = nil, baseDirectory: String? = nil) -> BackgroundSessionMetadata? {
        let id = sessionId.flatMap { $0.isEmpty ? nil : $0 }
        if let active = readActivePointer(baseDirectory: baseDirectory),
           id == nil || active.sessionId == id,
           let meta = readSession(at: URL(fileURLWithPath: active.sessionJsonPath)), meta.sessionId == active.sessionId { return meta }
        guard let summary = listSessions(baseDirectory: baseDirectory, limit: id == nil ? 1 : .max)
            .first(where: { id == nil || $0.sessionId == id }),
              var meta = readSession(at: URL(fileURLWithPath: summary.sessionJsonPath)) else { return nil }
        if summary.state == "interrupted" {
            meta.state = "interrupted"
            meta.videoState = nil
            for index in meta.segments.indices where meta.segments[index].status == "recording" {
                meta.segments[index].status = "interrupted"
            }
        }
        return meta
    }

    static func availableDiskBytes(at url: URL) -> Int64? {
        let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        if let important = values?.volumeAvailableCapacityForImportantUsage, important > 0 {
            return important
        }
        if let basic = values?.volumeAvailableCapacity {
            return Int64(basic)
        }
        return nil
    }
}
