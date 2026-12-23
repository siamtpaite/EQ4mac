import AppKit
import Observation
import ServiceManagement

/// "Open at login", kept by macOS itself (System Settings → General → Login Items).
@MainActor @Observable
final class LoginItem {
    static let shared = LoginItem()

    private(set) var isOn = false
    private(set) var problem: String?

    private init() { refresh() }

    /// The user can also change this in System Settings, so re-read it now and then.
    func refresh() {
        let status = SMAppService.mainApp.status
        isOn = status == .enabled || status == .requiresApproval
        if status == .requiresApproval {
            problem = "Allow EQ4mac under System Settings → General → Login Items."
        } else if status == .enabled {
            problem = nil
        }
    }

    func set(_ on: Bool) {
        problem = nil
        let path = Bundle.main.bundlePath
        if on && (path.hasPrefix("/Volumes/") || path.contains("/AppTranslocation/")) {
            problem = "Drag EQ4mac into Applications first, then turn this on."
            return
        }
        do {
            if on {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            problem = "macOS wouldn't change the login item: \(error.localizedDescription)"
        }
        let failure = problem
        refresh()
        problem = failure ?? problem
    }

    /// True when macOS started the app at login, not the user.
    static var launchedAtLogin: Bool {
        guard let event = NSAppleEventManager.shared().currentAppleEvent,
              event.eventID == kAEOpenApplication else { return false }
        return event.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
    }
}
