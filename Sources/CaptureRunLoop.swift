import AppKit

/// Main-queue Tasks can wait for AppKit's menu tracking loop to exit. Capture
/// work must progress in that loop, before any menu is dismissed.
enum CaptureRunLoop {
    static func perform(_ action: @escaping @MainActor () -> Void) {
        RunLoop.main.perform(inModes: [.default, .eventTracking, .modalPanel]) {
            MainActor.assumeIsolated { action() }
        }
        CFRunLoopWakeUp(CFRunLoopGetMain())
    }
}
