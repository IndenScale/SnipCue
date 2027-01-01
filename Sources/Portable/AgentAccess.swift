import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// A supported operation can still require live OS permission. A system
/// picker, on the other hand, cannot implement unattended window targeting.
enum CapabilityState {
    case available, requiresPermission, requiresSelection, unsupported, restricted

    var canRun: Bool { self == .available }
    var canOfferDirectTool: Bool {
        switch self {
        case .available, .requiresPermission: true
        case .requiresSelection, .unsupported, .restricted: false
        }
    }
}

/// Immutable, connection-local grant ceiling. Only the host can establish
/// application identities. A tool argument can never grant additional access.
struct AgentAccess {
    private let capture: Set<String>
    private let control: Set<String>

    init(captureIDs: Set<String>, controlIDs: Set<String>,
         windowCapture: CapabilityState, nativeControl: CapabilityState) {
        // --allow-control has always included capture of the same application.
        capture = windowCapture.canOfferDirectTool ? captureIDs.union(controlIDs) : []
        control = nativeControl.canOfferDirectTool ? controlIDs.intersection(capture) : []
    }

    var exposesCapture: Bool { !capture.isEmpty }
    var exposesControl: Bool { !control.isEmpty }
    func allowsCapture(of application: String) -> Bool { capture.contains(application) }
    func allowsControl(of application: String) -> Bool { control.contains(application) }
}

/// The host keeps native objects. A reused native handle alone never proves
/// identity. Different platforms can use different handle and process types.
struct AgentWindow<Handle: Equatable, ProcessID: Equatable> {
    struct Identity: Equatable {
        let id: Handle
        let pid: ProcessID
        let application: String
    }

    let identity: Identity
    let frame: CGRect

    /// A full-window recording can follow a moved window. A local recording
    /// fixes the original window frame, including while recording is paused.
    func permitsControl(of current: Self, recordingRect: CGRect?, selection: CGRect) -> Bool {
        guard identity == current.identity else { return false }
        guard let recordingRect else { return true }
        return frame == current.frame && recordingRect.contains(selection)
    }
}
