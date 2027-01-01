import ApplicationServices
import CoreGraphics

/// Non-prompting probes, always re-evaluated at use. Reading accessibility
/// elements and delivering process-directed wheels are different operations.
enum MacCapabilities {
    static var screenCapture: CapabilityState {
        CGPreflightScreenCaptureAccess() ? .available : .requiresPermission
    }
    static var accessibility: CapabilityState {
        AXIsProcessTrusted() ? .available : .requiresPermission
    }
    static var directedScroll: CapabilityState {
        CGPreflightPostEventAccess() ? .available : .requiresPermission
    }
}
