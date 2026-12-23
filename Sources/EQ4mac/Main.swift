import AppKit
import EQKit
import SwiftUI

@main
enum Main {
    static func main() {
        let arguments = CommandLine.arguments
        if let i = arguments.firstIndex(of: "--selftest"), i + 1 < arguments.count {
            SelfTest.run(report: URL(fileURLWithPath: arguments[i + 1]))
        } else if let i = arguments.firstIndex(of: "--systemtest"), i + 1 < arguments.count {
            SelfTest.runSystem(report: URL(fileURLWithPath: arguments[i + 1]))
        } else if let i = arguments.firstIndex(of: "--snapshot"), i + 1 < arguments.count {
            MainActor.assumeIsolated { Snapshot.render(to: URL(fileURLWithPath: arguments[i + 1])) }
        } else {
            EQ4macApp.main()
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    @MainActor static let state = EQEngineState()

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Two copies would capture each other's output and feed back.
        if let id = Bundle.main.bundleIdentifier,
           NSRunningApplication.runningApplications(withBundleIdentifier: id).contains(where: {
               $0 != .current && $0.processIdentifier < ProcessInfo.processInfo.processIdentifier
           }) {
            NSApp.terminate(nil)
            return
        }
        MainActor.assumeIsolated {
            if Self.state.wasOnAtQuit { Self.state.setPower(true) }
        }
        // no point drawing a spectrum nobody can see
        NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeOcclusionStateNotification, object: nil, queue: .main) { note in
            MainActor.assumeIsolated {
                guard let window = note.object as? NSWindow, window.title == "EQ4mac" else { return }
                Self.state.showsSpectrum = window.occlusionState.contains(.visible)
            }
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { Self.state.restart() }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated { Self.state.shutDown() }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

struct EQ4macApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        Window("EQ4mac", id: "main") {
            ContentView(state: AppDelegate.state)
                .frame(minWidth: 940, minHeight: 650)
        }
        .defaultSize(width: 1100, height: 700)

        MenuBarExtra("EQ4mac", systemImage: "slider.vertical.3") {
            MenuContent(state: AppDelegate.state)
        }
    }
}

struct MenuContent: View {
    let state: EQEngineState
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Toggle("EQ on", isOn: Binding(get: { state.isRunning || state.isStarting }, set: { state.setPower($0) }))
        Toggle("Bypass", isOn: Binding(get: { state.settings.bypass }, set: { state.setBypass($0) }))
        Picker("Compression", selection: Binding(get: { state.settings.compression },
                                                 set: { state.setCompression($0) })) {
            ForEach(CompressionLevel.allCases, id: \.self) { Text($0.title).tag($0) }
        }
        Divider()
        Button("Show EQ4mac") {
            openWindow(id: "main")
            NSApp.activate(ignoringOtherApps: true)
        }
        Button("Quit EQ4mac") { NSApp.terminate(nil) }.keyboardShortcut("q")
    }
}
