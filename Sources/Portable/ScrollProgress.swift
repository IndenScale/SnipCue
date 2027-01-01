import Foundation

struct ScrollFrameFeedback {
    let state: ScrollTrackingState
    let latency: TimeInterval
    let processing: TimeInterval
    let unlocatedSince: TimeInterval?
}

/// Used on the frame producer's serial queue, with monotonic seconds supplied
/// by that producer. The UI receives only a snapshot and a one-shot signal.
struct ScrollProgress {
    enum Notification: Equatable {
        case none, rebased, refresh(Int), lost, limit
    }
    static let lossInterval: TimeInterval = 0.25
    private(set) var unlocatedSince: TimeInterval?
    private var lossReported = false
    private var limitReported = false

    mutating func reportLoss(at now: TimeInterval) -> Bool {
        guard let since = unlocatedSince, !lossReported, now - since >= Self.lossInterval else { return false }
        lossReported = true
        return true
    }

    mutating func update(_ result: ScrollAppendResult, height: Int, at now: TimeInterval) -> Notification {
        let signal: Notification
        switch result {
        case .noOverlap:
            if unlocatedSince == nil { unlocatedSince = now }
            return reportLoss(at: now) ? .lost : .none
        case .rebased: signal = .rebased
        case .stitched(let newHeight): signal = .refresh(newHeight)
        case .unchanged: signal = unlocatedSince != nil ? .refresh(height) : .none
        case .limitReached:
            signal = limitReported ? .none : .limit
            limitReported = true
        }
        unlocatedSince = nil
        lossReported = false
        return signal
    }
}
