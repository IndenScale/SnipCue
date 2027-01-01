import Foundation

/// One instance per run. All timing is monotonic. The wheel is measured in
/// display points, whereas registration reports source pixels.
struct AutoScrollPacer {
    enum Step: Equatable {
        case wait, send(Int32), stopped, unlocated
    }

    let speed: Double
    private let initialStallLimit: TimeInterval
    private let start: TimeInterval
    private let initialFrame: Int?
    private var lastTick: TimeInterval
    private var lastProgress: TimeInterval
    private var furthest: Int
    private var hasMoved = false
    private var fraction = 0.0
    private var rate = 1.0
    private(set) var events = 0
    private(set) var points = 0

    init(height: CGFloat, position: Int, now: TimeInterval, initialFrame: Int? = nil, initialStallLimit: TimeInterval = 0.85) {
        speed = min(120, max(6, Double(height) * 0.4))
        self.initialStallLimit = initialStallLimit
        self.initialFrame = initialFrame
        start = now
        lastTick = now
        lastProgress = now
        furthest = position
    }

    mutating func tick(now: TimeInterval, feedback: ScrollFrameFeedback) -> Step {
        guard now > lastTick else { return .wait }
        // Discard lost time rather than catching up after a blocked run loop.
        let dt = min(now - lastTick, 1.0 / 30)
        lastTick = now
        if let since = feedback.unlocatedSince {
            fraction = 0
            rate = 0.35
            return now - since >= ScrollProgress.lossInterval ? .unlocated : .wait
        }
        if feedback.state.position > furthest {
            hasMoved = true
            lastProgress = now
            furthest = feedback.state.position
        }
        let stalled = now - lastProgress
        // Stop issuing input first. Give the renderer time to finish any
        // in-flight movement before reporting the end (or an unsupported view).
        // A shallow selection can legitimately take several ticks to accumulate
        // even one point. Use a time window that includes that first request.
        let cadence = 1 / speed
        if stalled >= (hasMoved ? max(0.48, 3 * cadence + 0.30) : initialStallLimit) { return .stopped }
        // A static page might only emit idle samples until the first wheel.
        // Do not let the cost of a cold first frame (or a previous run) prevent
        // that input. Lost registration still requires manual recovery above.
        let fresh = initialFrame != feedback.state.frames || hasMoved
        if stalled >= (hasMoved ? max(0.20, 3 * cadence + 0.08) : 0.40) || (fresh && feedback.latency > 0.18) {
            fraction = 0
            rate = 0.35
            return .wait
        }
        let delayed = (fresh && (feedback.latency > 0.055 || feedback.processing > 0.029)) ||
            (hasMoved && stalled > max(0.10, cadence + 0.08))
        let targetRate = delayed ? 0.45 : 1.0
        rate = min(targetRate, rate + dt * 1.6)
        let t = min(1, (now - start) / 0.25)
        fraction += speed * rate * t * t * (3 - 2 * t) * dt
        let delta = Int32(fraction + 1e-8)
        guard delta > 0 else { return .wait }
        fraction = max(0, fraction - Double(delta))
        events += 1
        points += Int(delta)
        return .send(delta)
    }
}
