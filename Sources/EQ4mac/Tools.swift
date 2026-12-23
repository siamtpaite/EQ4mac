import AppKit
import EQKit
import ServiceManagement
import SwiftUI

/// Checks the real capture path on this Mac: plays a quiet tone in a helper
/// process, taps only that process (muted), and measures what arrives.
enum SelfTest {
    /// Asks for the recording permission if needed and waits for the answer.
    private static func waitForPermission(_ log: (String) -> Void) -> Bool {
        if CapturePermission.status == .granted { return true }
        log("waiting for you to allow audio recording")
        CapturePermission.request { _ in }
        let deadline = Date().addingTimeInterval(120)
        while Date() < deadline && CapturePermission.status == .undecided { usleep(500_000) }
        return CapturePermission.status == .granted
    }

    static func run(report: URL) {
        var lines: [String] = []
        func log(_ line: String) {
            lines.append(line)
            try? lines.joined(separator: "\n").appending("\n").write(to: report, atomically: true, encoding: .utf8)
        }
        let tone = FileManager.default.temporaryDirectory.appendingPathComponent("eq4mac-tone.wav")
        let player = Process()
        func finish(_ code: Int32) -> Never {
            if player.isRunning { player.terminate() }
            try? FileManager.default.removeItem(at: tone)
            log(code == 0 ? "RESULT: PASS" : "RESULT: FAIL")
            exit(code)
        }

        guard waitForPermission(log) else {
            log("no recording permission")
            finish(1)
        }
        do {
            try writeTone(to: tone, seconds: 150)
            player.executableURL = URL(fileURLWithPath: "/usr/bin/afplay")
            player.arguments = [tone.path]
            try player.run()
        } catch {
            log("could not play the test tone: \(error.localizedDescription)")
            finish(1)
        }

        // Retry with a fresh capture so that granting permission mid-test is picked up.
        var audio: SystemAudio?
        let deadline = Date().addingTimeInterval(120)
        var heard = false
        var lastError = ""
        log("waiting for captured audio (allow the recording prompt if macOS shows one)")
        while Date() < deadline && !heard {
            usleep(500_000)
            do {
                audio = try SystemAudio(source: .silentTest(player.processIdentifier), settings: EQSettings())
            } catch {
                if error.localizedDescription != lastError { lastError = error.localizedDescription; log(lastError) }
                continue
            }
            for _ in 0..<16 where !heard {
                usleep(500_000)
                heard = audio!.processor.takeStats().inputPeak > 0.001
            }
            if !heard { audio?.stop(); audio = nil }
        }
        guard let audio, heard else {
            log("no audio arrived: recording permission was probably not granted")
            finish(1)
        }

        func measure(_ settings: EQSettings) -> (input: Float, output: Float, frames: UInt64) {
            audio.processor.apply(settings)
            usleep(500_000)
            _ = audio.processor.takeStats()
            let start = audio.processor.takeStats().frames
            usleep(1_500_000)
            let stats = audio.processor.takeStats()
            return (stats.inputPeak, stats.outputPeak, stats.frames - start)
        }
        var boosted = EQSettings()
        boosted.curves[0] = Curve(frequencies: [20, 20000], gains: [6, 6])
        var night = EQSettings()
        night.compression = .strong
        let flat = measure(EQSettings()), loud = measure(boosted), lifted = measure(night)
        audio.stop()

        let flatDB = 20 * log10(flat.output / flat.input), loudDB = 20 * log10(loud.output / loud.input)
        log("device: \(audio.deviceName), \(Int(audio.processor.sampleRate)) Hz, about \(Int(audio.latencySeconds * 1000)) ms delay")
        log(String(format: "captured peak %.4f (sent 0.0300)", flat.input))
        log(String(format: "flat EQ: %+.2f dB (want 0), +6 dB EQ: %+.2f dB (want about +6)", flatDB, loudDB))
        // the tone sits just under the strong setting's "quiet" line
        let liftDB = 20 * log10(lifted.output / lifted.input)
        log(String(format: "strong compression on a quiet tone: %+.2f dB (want about +2.3)", liftDB))
        log("frames in 1.5 s: \(flat.frames) (want about \(Int(audio.processor.sampleRate * 1.5)))")
        let ok = abs(flatDB) < 0.3 && abs(loudDB - 6) < 0.6 && abs(liftDB - 2.3) < 0.6
            && abs(Double(flat.frames) / (audio.processor.sampleRate * 1.5) - 1) < 0.15
        finish(ok ? 0 : 1)
    }

    /// Registers the login item, reads it back and removes it again.
    @MainActor static func runLogin(report: URL) {
        var lines: [String] = []
        let service = SMAppService.mainApp
        let wasOn = service.status == .enabled
        lines.append("before: status \(service.status.rawValue)")
        var ok = false
        do {
            if !wasOn { try service.register() }
            lines.append("registered: status \(service.status.rawValue) (1 = on, 2 = needs approval)")
            ok = service.status == .enabled || service.status == .requiresApproval
            if !wasOn { try service.unregister() }
            lines.append("removed again: status \(service.status.rawValue)")
        } catch {
            lines.append(error.localizedDescription)
        }
        lines.append(ok ? "RESULT: PASS" : "RESULT: FAIL")
        try? lines.joined(separator: "\n").appending("\n").write(to: report, atomically: true, encoding: .utf8)
        exit(ok ? 0 : 1)
    }

    /// The real system-wide route: capture everything but ourselves, play it on the
    /// current output. Audible: a quiet tone for a few seconds.
    static func runSystem(report: URL) {
        var lines: [String] = []
        func log(_ line: String) {
            lines.append(line)
            try? lines.joined(separator: "\n").appending("\n").write(to: report, atomically: true, encoding: .utf8)
        }
        let tone = FileManager.default.temporaryDirectory.appendingPathComponent("eq4mac-tone.wav")
        let player = Process()
        var ok = false
        guard waitForPermission(log) else {
            log("no recording permission")
            log("RESULT: FAIL")
            exit(1)
        }
        do {
            try writeTone(to: tone, seconds: 8)
            let audio = try SystemAudio(source: .system, settings: EQSettings())
            player.executableURL = URL(fileURLWithPath: "/usr/bin/afplay")
            player.arguments = [tone.path]
            try player.run()
            usleep(1_500_000)
            _ = audio.processor.takeStats()
            usleep(1_000_000)
            let early = audio.processor.takeStats()
            usleep(2_000_000)
            let late = audio.processor.takeStats()
            audio.stop()
            log("device: \(audio.deviceName), \(Int(audio.processor.sampleRate)) Hz")
            log(String(format: "captured %.4f then %.4f, played %.4f (tone is 0.0300)",
                       early.inputPeak, late.inputPeak, late.outputPeak))
            // feedback would make the level climb; other apps playing would raise it too
            ok = early.inputPeak > 0.02 && late.inputPeak < early.inputPeak * 1.2
                && abs(late.outputPeak - late.inputPeak) < 0.003
        } catch {
            log(error.localizedDescription)
        }
        if player.isRunning { player.terminate() }
        try? FileManager.default.removeItem(at: tone)
        log(ok ? "RESULT: PASS" : "RESULT: FAIL")
        exit(ok ? 0 : 1)
    }

    private static func writeTone(to url: URL, seconds: Int) throws {
        let rate = 48000, samples = rate * seconds
        var data = Data()
        func u32(_ v: Int) { withUnsafeBytes(of: UInt32(v).littleEndian) { data.append(contentsOf: $0) } }
        func u16(_ v: Int) { withUnsafeBytes(of: UInt16(v).littleEndian) { data.append(contentsOf: $0) } }
        data.append(contentsOf: Array("RIFF".utf8)); u32(36 + samples * 2)
        data.append(contentsOf: Array("WAVEfmt ".utf8)); u32(16); u16(1); u16(1); u32(rate); u32(rate * 2); u16(2); u16(16)
        data.append(contentsOf: Array("data".utf8)); u32(samples * 2)
        for i in 0..<samples {
            let v = Int16(0.03 * 32767 * sin(2 * .pi * 1000 * Double(i) / Double(rate)))
            withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) }
        }
        try data.write(to: url)
    }
}

/// Draws the window into a PNG with made-up data, without touching audio.
@MainActor enum Snapshot {
    static func render(to url: URL) {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        let suite = "eq4mac.snapshot"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let state = EQEngineState(defaults: defaults)
        state.setLayout(.thirtySix)
        for (i, f) in BandLayout.thirtySix.frequencies.enumerated() {
            state.setGain((10 * sin(log(f / 20) / log(1000) * 2.4 * .pi) * 10).rounded() / 10, band: i)
        }
        state.setMode(.midSide)
        state.setCompression(.medium)
        state.setOutput(uid: "snapshot", name: "Mac mini Speakers", volumeDB: -12)
        state.setVoiceBoost(true)
        state.setLowVolume(true)
        state.savePreset("Film")
        state.setOutput(uid: "snapshot", name: "Mac mini Speakers", volumeDB: -26)
        let before: [Float] = (0..<SpectrumAnalyzer.pointCount).map { i in
            let x = Float(i)
            let slope: Float = -38 - x * 0.18
            return slope + 6 * sin(x * 0.31)
        }
        state.showPreview(before: before, after: before.map { $0 + 5 })

        let size = NSSize(width: 1100, height: 760)
        let host = NSHostingView(rootView: ContentView(state: state).frame(width: size.width, height: size.height)
            .background(Color(white: 0.13)).environment(\.colorScheme, .dark))
        host.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = .windowBackgroundColor
        window.contentView = host
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        host.layoutSubtreeIfNeeded()
        let image = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
        host.cacheDisplay(in: host.bounds, to: image)
        try! image.representation(using: .png, properties: [:])!.write(to: url)
        defaults.removePersistentDomain(forName: suite)
    }
}
