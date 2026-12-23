import Foundation

/// Whether macOS lets this app record system audio. There is no public API for
/// this, and without asking first, Core Audio calls stall for 60 seconds and then
/// "succeed" while delivering silence. So this uses the same two private TCC
/// functions other tap-based apps use. If they ever disappear, we report
/// `.granted` and let macOS handle it the old way.
public enum CapturePermission {
    public enum Status: Sendable { case granted, denied, undecided }

    private typealias Preflight = @convention(c) (CFString, CFDictionary?) -> Int
    private typealias Request = @convention(c) (CFString, CFDictionary?, @escaping @convention(block) (Bool) -> Void) -> Void

    private static let service = "kTCCServiceAudioCapture" as CFString

    private static func function<T>(_ name: String, as type: T.Type) -> T? {
        guard let library = dlopen("/System/Library/PrivateFrameworks/TCC.framework/Versions/A/TCC", RTLD_NOW),
              let symbol = dlsym(library, name) else { return nil }
        return unsafeBitCast(symbol, to: type)
    }

    public static var status: Status {
        guard let preflight = function("TCCAccessPreflight", as: Preflight.self) else { return .granted }
        switch preflight(service, nil) {
        case 0: return .granted
        case 1: return .denied
        default: return .undecided
        }
    }

    /// Shows the macOS prompt if needed. `done` may arrive on any thread.
    public static func request(_ done: @escaping @Sendable (Bool) -> Void) {
        guard let request = function("TCCAccessRequest", as: Request.self) else { return done(true) }
        request(service, nil) { done($0) }
    }
}
