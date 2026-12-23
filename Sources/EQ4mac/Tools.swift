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

    /// Checks that left and right stay apart through live capture: a tone in one
    /// channel only, then each curve cut in turn. Silent, and other apps don't disturb it.
    static func runChannels(report: URL) {
        var lines: [String] = []
        func log(_ line: String) {
            lines.append(line)
            try? lines.joined(separator: "\n").appending("\n").write(to: report, atomically: true, encoding: .utf8)
        }
        guard waitForPermission(log) else {
            log("no recording permission")
            log("RESULT: FAIL")
            exit(1)
        }
        func cut(_ mode: ChannelMode, curve: Int) -> EQSettings {
            var s = EQSettings()
            s.mode = mode
            s.curves[curve] = Curve(frequencies: [20, 20000], gains: [-24, -24])
            return s
        }
        // For a tone on one side only, cutting mid or side leaves half of it on each speaker.
        func flat(_ mode: ChannelMode) -> EQSettings {
            var s = EQSettings()
            s.mode = mode
            return s
        }
        // nil for left or right means that speaker should be silent
        let cases: [(String, EQSettings, solo: Int?, left: Float?, right: Float?)] = [
            ("Left/Right, left cut ", cut(.leftRight, curve: 0), nil, -24, 0),
            ("Left/Right, right cut", cut(.leftRight, curve: 1), nil, 0, -24),
            ("Mid/Side, mid cut    ", cut(.midSide, curve: 0), nil, -5.5, -5.5),
            ("Mid/Side, side cut   ", cut(.midSide, curve: 1), nil, -5.5, -5.5),
            ("Hear only Left       ", flat(.leftRight), 0, 0, nil),
            ("Hear only Right      ", flat(.leftRight), 1, nil, 0),
            ("Hear only Mid        ", flat(.midSide), 0, -6, -6),
            ("Hear only Side       ", flat(.midSide), 1, -6, -6),
        ]
        let tone = FileManager.default.temporaryDirectory.appendingPathComponent("eq4mac-tone.wav")
        var ok = true
        for channel in [0, 1] {
            let player = Process()
            do {
                try writeTone(to: tone, seconds: 20, only: channel)
                player.executableURL = URL(fileURLWithPath: "/usr/bin/afplay")
                player.arguments = [tone.path]
                try player.run()
                usleep(1_500_000)
                let audio = try SystemAudio(source: .silentTest(player.processIdentifier), settings: EQSettings())
                usleep(1_000_000)
                log("\(channel == 0 ? "left" : "right")-only tone on \(audio.deviceName):")
                for test in cases {
                    audio.processor.apply(test.1, solo: test.solo)
                    usleep(600_000)
                    _ = audio.processor.takeStats()
                    usleep(900_000)
                    let stats = audio.processor.takeStats()
                    let got = 20 * log10(max(stats.outputPeak, 1e-6) / max(stats.inputPeak, 1e-6))
                    let want = channel == 0 ? test.left : test.right
                    let pass = stats.inputPeak > 0.02 && (want.map { abs(got - $0) < 1.5 } ?? (got < -60))
                    ok = ok && pass
                    log(String(format: "  %@ %+6.1f dB (want %@), captured %.4f %@", test.0, got,
                               want.map { String(format: "%+.1f", $0) } ?? "silence",
                               stats.inputPeak, pass ? "ok" : "WRONG"))
                }
                audio.stop()
            } catch {
                log(error.localizedDescription)
                ok = false
            }
            if player.isRunning { player.terminate() }
        }
        try? FileManager.default.removeItem(at: tone)
        log(ok ? "RESULT: PASS" : "RESULT: FAIL")
        exit(ok ? 0 : 1)
    }

    /// Mono, or with `only` set, a stereo file with the tone on that side (0 = left).
    private static func writeTone(to url: URL, seconds: Int, only: Int? = nil) throws {
        let rate = 48000, samples = rate * seconds, channels = only == nil ? 1 : 2
        var data = Data()
        func u32(_ v: Int) { withUnsafeBytes(of: UInt32(v).littleEndian) { data.append(contentsOf: $0) } }
        func u16(_ v: Int) { withUnsafeBytes(of: UInt16(v).littleEndian) { data.append(contentsOf: $0) } }
        let bytes = samples * channels * 2
        data.append(contentsOf: Array("RIFF".utf8)); u32(36 + bytes)
        data.append(contentsOf: Array("WAVEfmt ".utf8)); u32(16); u16(1); u16(channels); u32(rate)
        u32(rate * channels * 2); u16(channels * 2); u16(16)
        data.append(contentsOf: Array("data".utf8)); u32(bytes)
        for i in 0..<samples {
            let v = Int16(0.03 * 32767 * sin(2 * .pi * 1000 * Double(i) / Double(rate)))
            for channel in 0..<channels {
                u16(Int(UInt16(bitPattern: only == nil || only == channel ? v : 0)))
            }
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
