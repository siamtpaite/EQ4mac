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
        } else if let i = arguments.firstIndex(of: "--channeltest"), i + 1 < arguments.count {
            SelfTest.runChannels(report: URL(fileURLWithPath: arguments[i + 1]))
        } else if let i = arguments.firstIndex(of: "--logintest"), i + 1 < arguments.count {
            MainActor.assumeIsolated { SelfTest.runLogin(report: URL(fileURLWithPath: arguments[i + 1])) }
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
        let atLogin = LoginItem.launchedAtLogin
        MainActor.assumeIsolated {
            // before starting, so this output's own settings are loaded
            Self.state.followOutputDevice()
            if Self.state.wasOnAtQuit { Self.state.setPower(true) }
        }
        if atLogin {
            // sit quietly in the menu bar
            DispatchQueue.main.async {
                NSApp.windows.filter { $0.title == "EQ4mac" }.forEach { $0.close() }
                MainActor.assumeIsolated { Self.state.showsSpectrum = false }
            }
        }
        NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { LoginItem.shared.refresh() }
        }
        // don't leave one side muted with its button out of sight
        NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: nil, queue: .main) { note in
            MainActor.assumeIsolated {
                if (note.object as? NSWindow)?.title == "EQ4mac" { Self.state.soloEditing = false }
            }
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
            MainActor.assumeIsolated {
                Self.state.readOutput()
                Self.state.restart()
            }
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
                .frame(minWidth: 940, minHeight: 720)
        }
        .defaultSize(width: 1100, height: 760)

        MenuBarExtra("EQ4mac", systemImage: "slider.vertical.3") {
            MenuContent(state: AppDelegate.state)
        }
    }
}

struct MenuContent: View {
    let state: EQEngineState
    @Environment(\.openWindow) private var openWindow
    private let login = LoginItem.shared

    var body: some View {
        Toggle("EQ on", isOn: Binding(get: { state.isRunning || state.isStarting }, set: { state.setPower($0) }))
        Toggle("Bypass", isOn: Binding(get: { state.settings.bypass }, set: { state.setBypass($0) }))
        Picker("Compression", selection: Binding(get: { state.settings.compression },
                                                 set: { state.setCompression($0) })) {
            ForEach(CompressionLevel.allCases, id: \.self) { Text($0.title).tag($0) }
        }
        Toggle("Voice boost", isOn: Binding(get: { state.settings.voiceBoost }, set: { state.setVoiceBoost($0) }))
        Toggle("Low-volume mode", isOn: Binding(get: { state.settings.lowVolume }, set: { state.setLowVolume($0) }))
            .disabled(state.volumeDB == nil && !state.settings.lowVolume)
        if !state.presets.isEmpty {
            Menu("Preset") {
                ForEach(state.presets, id: \.name) { preset in
                    Toggle(preset.name, isOn: Binding(get: { state.activePresetName == preset.name },
                                                      set: { _ in state.applyPreset(preset.name) }))
                }
            }
        }
        Divider()
        Toggle("Open at login", isOn: Binding(get: { login.isOn }, set: { login.set($0) }))
        if state.errorMessage != nil {
            // the window may be closed, e.g. after starting at login
            Text("The EQ couldn't start. Show EQ4mac for details.")
        }
        Button("Show EQ4mac") {
            openWindow(id: "main")
            NSApp.activate(ignoringOtherApps: true)
        }
        Button("Quit EQ4mac") { NSApp.terminate(nil) }.keyboardShortcut("q")
    }
}
