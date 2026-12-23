import CoreAudio
import EQCore
import EQKit
import Foundation

var failures = 0
func check(_ ok: Bool, _ name: String, _ detail: @autoclosure () -> String = "") {
    let extra = detail()
    print("\(ok ? "ok  " : "FAIL") \(name)\(extra.isEmpty ? "" : "  [\(extra)]")")
    if !ok { failures += 1 }
}

func sine(_ frequency: Double, amplitude: Double, count: Int, sampleRate: Double = 48000) -> [Float] {
    (0..<count).map { Float(amplitude * sin(2 * .pi * frequency * Double($0) / sampleRate)) }
}

func rms(_ x: ArraySlice<Float>) -> Double {
    (x.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(x.count)).squareRoot()
}

func gainDB(_ settings: EQSettings, at f: Double, mono: Bool = true, sampleRate: Double = 48000) -> (Double, Double) {
    let p = Processor(sampleRate: sampleRate)!
    p.apply(settings)
    let x = sine(f, amplitude: 0.1, count: Int(sampleRate), sampleRate: sampleRate)
    let out = p.process(left: x, right: mono ? x : x.map { -$0 })
    let tail = Int(sampleRate / 2)..<Int(sampleRate)
    return (20 * log10(rms(out.left[tail]) / rms(x[tail]) + 1e-12),
            20 * log10(rms(out.right[tail]) / rms(x[tail]) + 1e-12))
}

func settings(_ layout: BandLayout, _ gains: (Int, Double) -> Double) -> EQSettings {
    var s = EQSettings()
    s.layout = layout
    s.curves[0] = Curve(frequencies: layout.frequencies,
                        gains: layout.frequencies.indices.map { gains($0, layout.frequencies[$0]) })
    return s
}

// MARK: bands
for layout in BandLayout.allCases {
    let f = layout.frequencies
    check(f.count == layout.rawValue && abs(f[0] - 20) < 1e-9 && abs(f.last! - 20000) < 1e-6 && f == f.sorted(),
          "\(layout.rawValue) bands run 20 Hz to 20 kHz")
}

// MARK: slider accuracy
for layout in BandLayout.allCases {
    for rate in [44100.0, 48000, 96000, 192000] {
        let s = settings(layout) { _, _ in 6 }
        let filters = s.filters(curve: 0, sampleRate: rate)
        let response = (0...600).map { responseDB(of: filters, at: 20 * pow(1000, Double($0) / 600), sampleRate: rate) }
        check(response.min()! > 5.7 && response.max()! < 6.3, "\(layout.rawValue) bands all at +6 stay near +6 @\(Int(rate))",
              String(format: "%.2f … %.2f dB", response.min()!, response.max()!))
    }
    // gentle slope: what a listener would actually draw
    let s = settings(layout) { _, f in 8 * sin(log(f / 20) / log(1000) * 2 * .pi) }
    let filters = s.filters(curve: 0, sampleRate: 48000)
    let worst = zip(layout.frequencies, s.curves[0].gains)
        .map { abs(responseDB(of: filters, at: $0, sampleRate: 48000) - $1) }.max()!
    check(worst < 0.25, "\(layout.rawValue) bands follow a smooth curve", String(format: "worst %.2f dB", worst))

    let zigzag = settings(layout) { i, _ in i % 2 == 0 ? 12 : -12 }
    let z = zigzag.filters(curve: 0, sampleRate: 48000)
    let peak = (0...600).map { abs(responseDB(of: z, at: 20 * pow(1000, Double($0) / 600), sampleRate: 48000)) }.max()!
    check(peak.isFinite && peak < 20, "\(layout.rawValue) bands survive a ±12 zigzag", String(format: "peak %.1f dB", peak))
}
do {
    let s = settings(.thirtySix) { _, _ in 6 }
    let filters = s.filters(curve: 0, sampleRate: 16000)   // Bluetooth headset call rate
    let r = responseDB(of: filters, at: 1000, sampleRate: 16000)
    check(abs(r - 6) < 0.7, "low sample rate (16 kHz) stays stable", String(format: "%.2f dB at 1 kHz", r))
}

// MARK: engine
do {
    let p = Processor(sampleRate: 48000)!
    p.apply(EQSettings())
    var generator = SystemRandomNumberGenerator()
    let x = (0..<4000).map { _ in Float.random(in: -0.5...0.5, using: &generator) }
    let out = p.process(left: x, right: x)
    let d = p.latencyFrames
    let error = (0..<(x.count - d)).map { abs(out.left[$0 + d] - x[$0]) }.max()!
    check(error < 1e-9, "flat EQ leaves audio unchanged apart from delay", "delay \(d) samples, error \(error)")
}
do {
    var s = settings(.twelve) { i, _ in i == 6 ? 9 : 0 }
    s.preampDB = -3
    let f = BandLayout.twelve.frequencies[6]
    let (l, _) = gainDB(s, at: f)
    check(abs(l - 6) < 0.3, "measured boost matches slider plus preamp", String(format: "%.2f dB", l))
}
do {
    let p = Processor(sampleRate: 48000)!
    var s = settings(.thirtySix) { _, _ in 12 }
    s.preampDB = 24
    p.apply(s)
    var x = (0..<96000).map { _ in Float.random(in: -1...1) }
    for i in stride(from: 0, to: x.count, by: 977) { x[i] = i % 2 == 0 ? 4 : -4 }
    let out = p.process(left: x, right: x)
    let peak = max(out.left.map(abs).max()!, out.right.map(abs).max()!)
    check(peak <= 0.9886, "limiter never lets a sample clip", "peak \(peak)")
    check(p.takeStats().limiterGain < 1, "limiter reports that it acted")
}
do {
    var s = EQSettings()
    s.mode = .midSide
    let p = Processor(sampleRate: 48000)!
    p.apply(s)
    let l = sine(300, amplitude: 0.3, count: 4000), r = sine(1700, amplitude: 0.2, count: 4000)
    let out = p.process(left: l, right: r)
    let d = p.latencyFrames
    var error: Float = 0
    for i in 0..<(4000 - d) {
        error = Float.maximum(error, abs(out.left[i + d] - l[i]))
        error = Float.maximum(error, abs(out.right[i + d] - r[i]))
    }
    check(error < 1e-6, "flat mid/side decodes back to the original")

    s.curves[1] = Curve(frequencies: [20, 20000], gains: [-24, -24])   // turn the sides down
    let mono = gainDB(s, at: 1000, mono: true), wide = gainDB(s, at: 1000, mono: false)
    check(abs(mono.0) < 0.1 && wide.0 < -18, "side curve changes only the side signal",
          String(format: "centre %.2f dB, sides %.1f dB", mono.0, wide.0))
}
do {
    var s = EQSettings()
    s.mode = .leftRight
    s.curves[1] = Curve(frequencies: [20, 20000], gains: [-6, -6])
    let (l, r) = gainDB(s, at: 1000)
    check(abs(l) < 0.1 && abs(r + 6) < 0.7, "left and right are independent", String(format: "%.2f / %.2f dB", l, r))
    s.bypass = true
    let (bl, br) = gainDB(s, at: 1000)
    check(abs(bl) < 0.01 && abs(br) < 0.01, "bypass passes audio through")
}
do {
    let p = Processor(sampleRate: 48000)!
    let x = sine(100, amplitude: 0.2, count: 96000)
    var out: [Float] = []
    var index = 0, step = 0
    while index < x.count {
        let end = min(x.count, index + 4800)
        let layout = BandLayout.allCases[step % 3]
        var s = settings(layout) { _, f in step % 2 == 0 ? 0 : (f < 300 ? 6 : -3) }
        s.mode = step % 5 == 4 ? .midSide : .stereo
        s.bypass = step % 7 == 6
        p.apply(s)
        let chunk = Array(x[index..<end])
        out += p.process(left: chunk, right: chunk).left
        index = end; step += 1
    }
    let jump = (200..<out.count).map { abs(out[$0] - out[$0 - 1]) }.max()!
    // the steepest legitimate step of a 100 Hz tone at +6 dB
    check(jump < 0.0075, "switching bands, modes and bypass while playing makes no click", "largest step \(jump)")
}
do {
    let p = Processor(sampleRate: 48000)!
    p.apply(settings(.twelve) { _, _ in 6 })
    var x = sine(440, amplitude: 0.1, count: 4800)
    x[100] = .nan; x[200] = .infinity
    let out = p.process(left: x, right: x)
    check(out.left.allSatisfy(\.isFinite) && rms(out.left[2400...]) > 0.05, "bad samples don't break the filters")
}
do {
    var s = settings(.twelve) { _, _ in 9 }
    s.autoGain = true
    let p = Processor(sampleRate: 48000)!
    p.apply(s)
    let x = sine(1000, amplitude: 0.1, count: 48000 * 4)
    let out = p.process(left: x, right: x)
    let change = 20 * log10(rms(out.left[(48000 * 3)...]) / rms(x[(48000 * 3)...]))
    check(abs(change) < 0.5, "auto-gain keeps loudness level when bands are boosted", String(format: "%.2f dB", change))
}

// MARK: compression
func db(_ x: Double) -> Double { pow(10, x / 20) }
func compressed(_ level: CompressionLevel) -> EQSettings {
    var s = EQSettings()
    s.compression = level
    return s
}
/// Gain applied to a steady 1 kHz tone at `input` dB, once it has settled.
func steadyGain(_ level: CompressionLevel, _ input: Double, sampleRate: Double = 48000) -> Double {
    let p = Processor(sampleRate: sampleRate)!
    p.apply(compressed(level))
    let n = Int(sampleRate * 8)
    let x = sine(1000, amplitude: db(input), count: n, sampleRate: sampleRate)
    let out = p.process(left: x, right: x)
    let tail = (n - Int(sampleRate))..<n
    return 20 * log10(rms(out.left[tail]) / rms(x[tail]))
}
for (input, expected, name) in [(-45.0, 7.5, "lifts a whisper"), (-27.0, 0.0, "leaves dialogue alone"),
                                (-10.0, -8.0, "turns down an explosion"), (-75.0, 0.0, "doesn't lift hiss")] {
    let g = steadyGain(.medium, input)
    check(abs(g - expected) < 0.4, "medium compression \(name)", String(format: "%.0f dB in, %+.2f dB", input, g))
}
for rate in [44100.0, 96000] {
    let g = steadyGain(.medium, -45, sampleRate: rate)
    check(abs(g - 7.5) < 0.4, "compression is the same @\(Int(rate))", String(format: "%+.2f dB", g))
}
do {
    let spread = CompressionLevel.allCases.map { (-45 + steadyGain($0, -45), -10 + steadyGain($0, -10)) }
        .map { $0.1 - $0.0 }
    check(spread == spread.sorted(by: >) && abs(spread[0] - 35) < 0.1, "each step narrows the loud-to-quiet range more",
          spread.map { String(format: "%.1f", $0) }.joined(separator: " > ") + " dB")
}
do {
    // a long whisper, then a sudden bang
    let p = Processor(sampleRate: 48000)!
    p.apply(compressed(.strong))
    let quiet = sine(1000, amplitude: db(-45), count: 48000 * 4)
    let bang = sine(1000, amplitude: db(-3), count: 48000)
    _ = p.process(left: quiet, right: quiet)
    let out = p.process(left: bang, right: bang)
    let settled = 20 * log10(Double(out.left[2400..<4800].map(abs).max()!))
    check(out.left.map(abs).max()! <= 0.9886 && settled < -15, "a sudden bang is caught within 50 ms",
          String(format: "%.1f dB peak after 50 ms (in: -3)", settled))
    let after = p.process(left: Array(quiet[0..<48000 * 3]), right: Array(quiet[0..<48000 * 3]))
    let early = 20 * log10(rms(after.left[4800..<9600]) / rms(quiet[4800..<9600]))
    let late = 20 * log10(rms(after.left[(48000 * 5 / 2)...]) / rms(quiet[(48000 * 5 / 2)..<(48000 * 3)]))
    check(early < 3 && late > 10, "quiet sound comes back up gradually",
          String(format: "%+.1f dB at 0.1 s, %+.1f dB at 2.5 s", early, late))
}
do {
    // an explosion, then someone speaks
    let p = Processor(sampleRate: 48000)!
    p.apply(compressed(.strong))
    let bang = sine(1000, amplitude: db(-3), count: 48000)
    let line = sine(1000, amplitude: db(-27), count: 48000)
    _ = p.process(left: bang, right: bang)
    let out = p.process(left: line, right: line)
    let soon = 20 * log10(rms(out.left[19200..<24000]) / rms(line[19200..<24000]))
    check(soon > -3, "a line right after a bang isn't swallowed", String(format: "%+.1f dB after 0.4 s", soon))
}
do {
    // quiet speech: short bursts with silent gaps
    let p = Processor(sampleRate: 48000)!
    p.apply(compressed(.medium))
    let word = sine(1000, amplitude: db(-45), count: 14400), gap = [Float](repeating: 0, count: 14400)
    var gains: [Double] = []
    for i in 0..<20 {
        let out = p.process(left: word + gap, right: word + gap)
        if i >= 10 { gains.append(20 * log10(rms(out.left[4800..<14400]) / rms(word[4800..<14400]))) }
    }
    check(gains.max()! - gains.min()! < 0.5 && gains.min()! > 5, "pauses between words don't make it pump",
          String(format: "%+.1f … %+.1f dB", gains.min()!, gains.max()!))
}
do {
    let p = Processor(sampleRate: 48000)!
    p.apply(compressed(.strong))
    let l = sine(1000, amplitude: db(-6), count: 48000), r = l.map { $0 * 0.25 }
    let out = p.process(left: l, right: r)
    let ratio = rms(out.right[24000...]) / rms(out.left[24000...])
    check(abs(ratio - 0.25) < 1e-4, "compression doesn't shift the stereo picture")
}
do {
    let p = Processor(sampleRate: 48000)!
    let x = sine(100, amplitude: db(-45), count: 48000 * 6)
    var out: [Float] = []
    var index = 0, step = 0
    while index < x.count {
        let end = min(x.count, index + 24000)
        var s = compressed(CompressionLevel.allCases[step % 4])
        s.bypass = step % 5 == 4
        p.apply(s)
        let chunk = Array(x[index..<end])
        out += p.process(left: chunk, right: chunk).left
        index = end; step += 1
    }
    let jump = (200..<out.count).map { abs(out[$0] - out[$0 - 1]) }.max()!
    check(jump < 0.0006, "changing compression while playing makes no click", "largest step \(jump)")
    var s = compressed(.strong)
    s.bypass = true
    let (bl, _) = gainDB(s, at: 1000)
    check(abs(bl) < 0.01, "bypass also switches compression off")
}
do {
    // settings saved before compression existed
    var old = EQSettings()
    old.preampDB = -5
    let json = try! JSONEncoder().encode(old)
    check(!String(decoding: json, as: UTF8.self).contains("compression")
          && (try? JSONDecoder().decode(EQSettings.self, from: json)) == old, "earlier saved settings still load")
    let new = compressed(.medium)
    let saved = try! JSONEncoder().encode(new)
    check((try? JSONDecoder().decode(EQSettings.self, from: saved)) == new, "compression level is saved")
}
do {
    var s = settings(.thirtySix) { i, _ in Double(i % 3) }
    s.mode = .midSide
    s.compression = .strong
    let p = Processor(sampleRate: 48000)!
    p.apply(s)
    let x = sine(500, amplitude: 0.1, count: 512)
    let start = Date()
    for _ in 0..<(48000 * 20 / 512) { _ = p.process(left: x, right: x) }
    let load = Date().timeIntervalSince(start) / 20
    check(load < 0.15, "heaviest setting is cheap to run", String(format: "%.1f%% of one core", load * 100))
}

// MARK: audio callback channel mapping
do {
    let p = Processor(sampleRate: 48000)!
    p.apply(EQSettings())
    let frames = 600
    // input: a 1-channel mic buffer, then the interleaved stereo capture
    var mic = [Float](repeating: 0.9, count: frames)
    var tap = (0..<frames * 2).map { $0 % 2 == 0 ? Float(0.25) : Float(-0.5) }
    var output = [Float](repeating: 7, count: frames * 4)   // 4-channel device
    let context = UnsafeMutablePointer<EQIOContext>.allocate(capacity: 1)
    let handle = Mirror(reflecting: p).children.first { $0.label == "handle" }!.value as! OpaquePointer
    context.initialize(to: EQIOContext(engine: handle, inputFirstChannel: 1, outputLeftChannel: 2,
                                       outputRightChannel: 3, silentOutput: 0))
    var time = AudioTimeStamp()
    let input = AudioBufferList.allocate(maximumBuffers: 2)
    let out = AudioBufferList.allocate(maximumBuffers: 1)
    mic.withUnsafeMutableBytes { m in
        tap.withUnsafeMutableBytes { t in
            output.withUnsafeMutableBytes { o in
                input[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(m.count), mData: m.baseAddress)
                input[1] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(t.count), mData: t.baseAddress)
                out[0] = AudioBuffer(mNumberChannels: 4, mDataByteSize: UInt32(o.count), mData: o.baseAddress)
                _ = eq_io_proc(0, &time, input.unsafePointer, &time, out.unsafeMutablePointer, &time, context)
            }
        }
    }
    let last = (frames - 1) * 4
    check(Array(output[last..<last + 4]) == [0, 0, 0.25, -0.5],
          "callback skips the mic, writes the chosen pair, silences the rest", "\(output[last..<last + 4])")
}

// MARK: threads
do {
    let p = Processor(sampleRate: 48000)!
    let done = DispatchSemaphore(value: 0)
    Thread.detachNewThread {
        let x = sine(500, amplitude: 0.2, count: 256)
        for _ in 0..<3000 { _ = p.process(left: x, right: x) }
        done.signal()
    }
    var published = 0
    while done.wait(timeout: .now()) == .timedOut {
        p.apply(settings(BandLayout.allCases[published % 3]) { i, _ in Double((i + published) % 5) })
        _ = p.takeStats()
        published += 1
    }
    check(published > 0, "changing settings while audio runs is safe", "\(published) updates")
}

// MARK: curves
do {
    let original = settings(.twelve) { i, _ in Double(i % 4) - 1.5 }.curves[0]
    check(original.values(for: .twelve) == original.gains, "curve survives switching band count and back")
    check(original.values(for: .thirtySix).count == 36, "curve resamples to 36 sliders")
}

// MARK: import
do {
    let autoEQ = """
    Preamp: -6.4 dB
    Filter 1: ON LSC Fc 105 Hz Gain 5.5 dB Q 0.70
    Filter 2: ON PK Fc 2000 Hz Gain -3.2 dB Q 1.41
    Filter 3: OFF PK Fc 3000 Hz Gain 9.0 dB Q 1.00
    Filter 4: ON HSC Fc 10000 Hz Gain 2.0 dB Q 0.70
    """
    let p = try PresetImporter.parse(autoEQ)
    check(p.preampDB == -6.4 && p.filters.count == 3 && p.filters[0].kind == .lowShelf, "AutoEQ parametric file")
    check(abs(p.curve().value(at: 30) - 5.5) < 0.5, "low shelf lands on the curve")

    let graphic = try PresetImporter.parse("GraphicEQ: 20 -2.0; 200 -4.0; 2000 1.5; 20000 0.0")
    check(graphic.graphic != nil && abs(graphic.curve().value(at: 200) + 4) < 0.1, "AutoEQ graphic file")

    let rew = """
    Filter Settings file
    Room EQ V5.31
    Equaliser: Generic
    Filter  1: ON  PK       Fc   63,00 Hz  Gain  -5,0 dB  Q  4,00
    Filter  2: ON  PK       Fc   1,250 Hz  Gain   2.0 dB  BW Oct 1.00
    Filter  3: ON  None
    Filter  4: ON  AP       Fc   100 Hz  Q 1.0
    """
    let r = try PresetImporter.parse(rew)
    check(r.filters.count == 2 && r.filters[0].frequency == 63 && r.filters[0].q == 4 && r.filters[1].frequency == 1250
          && abs(r.filters[1].q - 1.414) < 0.01, "REW file, comma decimals and octave widths")
    check(r.warnings.count == 1, "unsupported filter type is reported", r.warnings.joined())
} catch {
    check(false, "preset parsing", "\(error)")
}
check((try? PresetImporter.parse("hello\n1 2 3")) == nil, "a non-preset file is rejected")
check((try? PresetImporter.parse("Filter 1: ON PK Fc abc Hz Gain nan dB Q 0")) == nil, "a broken preset is rejected")

// MARK: app state (never starts audio)
@MainActor func appStateTests() {
  do {
    let suite = "eq4mac.tests"
    let defaults = UserDefaults(suiteName: suite)!
    defaults.removePersistentDomain(forName: suite)
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("eq4mac-test-preset.txt")
    try "Preamp: -4 dB\nFilter 1: ON PK Fc 3000 Hz Gain -8 dB Q 6\n".write(to: file, atomically: true, encoding: .utf8)
    defer { try? FileManager.default.removeItem(at: file); defaults.removePersistentDomain(forName: suite) }

    let state = EQEngineState(defaults: defaults)
    state.importPreset(file, exact: false)
    check(state.settings.preampDB == -4 && state.sliderValues.min()! < -0.5, "import onto sliders sets pre-amp and curve")
    check(state.notice?.contains("can't follow") == true, "a narrow filter warns that sliders lose detail", state.notice ?? "")
    state.importPreset(file, exact: true)
    check(state.settings.exactFilters.count == 1 && state.settings.curves[0].isFlat, "exact import keeps the file's filter")
    let peak = state.responseCurves[0].min()!
    check(peak < -7.5, "the graph shows the exact filter", String(format: "%.1f dB", peak))

    state.setGain(5, band: 2)
    state.setMode(.midSide)
    check(state.settings.curves[1] == state.settings.curves[0] && state.responseCurves.count == 2,
          "switching to mid/side starts both curves the same")
    state.selectedCurve = 1
    state.setGain(-7, band: 2)
    check(state.settings.curves[0] != state.settings.curves[1], "mid and side edit separately")
    check(EQEngineState(defaults: defaults).settings == state.settings, "settings are saved and restored")
    state.reset()
    check(state.settings.curves[0].isFlat && state.settings.exactFilters.isEmpty && state.settings.preampDB == 0, "reset clears everything")
    check(!state.isRunning && !state.isStarting, "none of this started audio")
} catch {
    check(false, "app state", "\(error)")
  }
}
MainActor.assumeIsolated { appStateTests() }

// MARK: voice boost
do {
    var s = EQSettings()
    s.voiceBoost = true
    let (speech, _) = gainDB(s, at: 2500)
    let (bass, _) = gainDB(s, at: 100)
    let (sides, _) = gainDB(s, at: 2500, mono: false)
    check(speech > 4.5 && speech < 6.5, "voice boost lifts speech in the centre", String(format: "%+.2f dB at 2.5 kHz", speech))
    check(abs(bass) < 0.2, "voice boost leaves bass alone", String(format: "%+.2f dB at 100 Hz", bass))
    check(abs(sides) < 0.01, "voice boost leaves the sides alone", String(format: "%+.3f dB", sides))
    s.mode = .leftRight
    let (lr, _) = gainDB(s, at: 2500)
    check(abs(lr - speech) < 0.01, "voice boost works the same in left/right mode")
    s.bypass = true
    let (off, _) = gainDB(s, at: 2500)
    check(abs(off) < 0.01, "bypass also switches voice boost off")
}

// MARK: hearing one side
do {
    // different tones on each side, so any leak shows
    let l = sine(300, amplitude: 0.2, count: 24000), r = sine(1700, amplitude: 0.1, count: 24000)
    func play(_ s: EQSettings, solo: Int?) -> (left: [Float], right: [Float]) {
        let p = Processor(sampleRate: 48000)!
        p.apply(s, solo: solo)
        let out = p.process(left: l, right: r)
        let d = p.latencyFrames
        return (Array(out.left[(d + 4000)...]), Array(out.right[(d + 4000)...]))
    }
    func same(_ a: [Float], _ b: (Int) -> Float) -> Bool {
        a.indices.allSatisfy { abs(a[$0] - b($0 + 4000)) < 1e-5 }
    }
    var s = EQSettings()
    s.mode = .leftRight
    let left = play(s, solo: 0), right = play(s, solo: 1)
    check(same(left.left, { l[$0] }) && left.right.allSatisfy { $0 == 0 }, "hear only Left mutes the right side")
    check(same(right.right, { r[$0] }) && right.left.allSatisfy { $0 == 0 }, "hear only Right mutes the left side")
    s.voiceBoost = true
    check(play(s, solo: 0).right.allSatisfy { $0 == 0 }, "voice boost doesn't leak into the muted side")
    s.voiceBoost = false
    s.mode = .midSide
    let mid = play(s, solo: 0), side = play(s, solo: 1)
    check(same(mid.left, { 0.5 * (l[$0] + r[$0]) }) && mid.left == mid.right, "hear only Mid plays the shared part on both")
    check(same(side.left, { 0.5 * (l[$0] - r[$0]) }) && zip(side.left, side.right).allSatisfy { $0 == -$1 },
          "hear only Side plays the difference")
    s.mode = .stereo
    check(same(play(s, solo: 0).right, { r[$0] }), "stereo ignores it")
    s.mode = .leftRight
    s.bypass = true
    check(same(play(s, solo: 0).right, { r[$0] }), "bypass ignores it")
}
@MainActor func soloStateTests() {
    let suite = "eq4mac.tests.solo"
    let defaults = UserDefaults(suiteName: suite)!
    defaults.removePersistentDomain(forName: suite)
    defer { defaults.removePersistentDomain(forName: suite) }
    let state = EQEngineState(defaults: defaults)
    state.setMode(.leftRight)
    state.soloEditing = true
    state.selectedCurve = 1
    check(state.soloCurve == 1, "hear-only follows the side being edited")
    check(EQEngineState(defaults: defaults).soloCurve == nil, "hear-only is never saved")
    state.setMode(.midSide)
    check(!state.soloEditing && state.soloCurve == nil, "changing channel mode ends hear-only")
    state.soloEditing = true
    state.reset()
    check(!state.soloEditing, "reset ends hear-only")
}
MainActor.assumeIsolated { soloStateTests() }

// MARK: low-volume mode
do {
    check(LowVolume(drop: 0).bassDB == 0 && LowVolume(drop: -10).bassDB == 0 && LowVolume(drop: .nan).bassDB == 0,
          "low-volume mode adds nothing at or above normal volume")
    let deep = LowVolume(drop: 80)
    check(deep.bassDB == 9 && deep.trebleDB == 3, "low-volume lift is capped")
    var s = EQSettings()
    s.lowVolume = true
    func level(_ f: Double, _ drop: Double) -> Double {
        let p = Processor(sampleRate: 48000)!
        p.apply(s, volumeDrop: drop)
        let x = sine(f, amplitude: 0.05, count: 48000)
        let out = p.process(left: x, right: x)
        return 20 * log10(rms(out.left[24000...]) / rms(x[24000...]))
    }
    check(abs(level(1000, 0)) < 0.05 && abs(level(40, 0)) < 0.05, "at normal volume the sound is unchanged")
    let low = level(40, 20), mid = level(1000, 20), high = level(14000, 20)
    check(low - mid > 5 && high - mid > 1.5 && mid < -2.5 && mid > -3.5, "turned down, bass and treble are lifted",
          String(format: "40 Hz %+.1f, 1 kHz %+.1f, 14 kHz %+.1f dB", low, mid, high))
    check(s.filters(curve: 0, sampleRate: 48000, volumeDrop: 0).count == s.filters(curve: 0, sampleRate: 48000, volumeDrop: 30).count,
          "volume changes keep the same filter count")

    let p = Processor(sampleRate: 48000)!
    let x = sine(100, amplitude: 0.1, count: 96000)
    var out: [Float] = []
    var index = 0, step = 0
    while index < x.count {
        let end = min(x.count, index + 4800)
        var next = EQSettings()
        next.lowVolume = step % 6 < 3
        next.voiceBoost = step % 4 < 2
        p.apply(next, volumeDrop: Double(step % 5) * 2)
        let chunk = Array(x[index..<end])
        out += p.process(left: chunk, right: chunk).left
        index = end; step += 1
    }
    let jump = (200..<out.count).map { abs(out[$0] - out[$0 - 1]) }.max()!
    check(jump < 0.0035, "volume steps and the two switches make no click", "largest step \(jump)")
}

// MARK: presets and outputs
@MainActor func presetTests() {
    let suite = "eq4mac.tests.presets"
    let defaults = UserDefaults(suiteName: suite)!
    defaults.removePersistentDomain(forName: suite)
    defer { defaults.removePersistentDomain(forName: suite) }

    // settings from before presets existed belong to the first output seen
    let state = EQEngineState(defaults: defaults)
    state.setGain(6, band: 1)
    state.setOutput(uid: "speakers", name: "Speakers", volumeDB: -10)
    check(state.sliderValues[1] == 6, "the first output keeps the settings you already had")

    state.savePreset("  Film ")
    check(state.presets.map(\.name) == ["Film"] && state.activePresetName == "Film", "a preset saves under its trimmed name")
    state.setBypass(true)
    check(state.activePresetName == "Film", "bypass isn't part of a preset")
    state.setBypass(false)
    state.setGain(-4, band: 1)
    check(state.activePresetName == nil, "an edit shows as not saved")
    state.savePreset("film")
    check(state.presets.count == 1 && state.presets[0].name == "film", "saving under the same name replaces")
    state.savePreset("")
    check(state.presets.count == 1, "a blank name saves nothing")
    state.setVoiceBoost(true)
    state.savePreset("Speech")
    state.applyPreset("film")
    check(!state.settings.voiceBoost && state.sliderValues[1] == -4, "applying a preset restores its sound")

    state.setOutput(uid: "phones", name: "Headphones", volumeDB: -20)
    check(state.settings.curves[0].isFlat && state.notice?.contains("Headphones") == true, "a new output starts flat and says so")
    state.setGain(3, band: 5)
    state.setOutput(uid: "speakers", name: "Speakers", volumeDB: -10)
    check(state.sliderValues[1] == -4 && state.sliderValues[5] == 0, "the speakers get their settings back")
    state.setOutput(uid: "phones", name: "Headphones", volumeDB: -20)
    check(state.sliderValues[5] == 3 && state.sliderValues[1] == 0, "so do the headphones")

    // a restart on the same output changes nothing; a restart on another one switches
    let again = EQEngineState(defaults: defaults)
    again.setOutput(uid: "speakers", name: "Speakers", volumeDB: -10)
    check(again.sliderValues[1] == -4 && again.presets.count == 2, "presets and outputs survive a restart")

    // low-volume mode measures from the level where it was switched on
    again.setLowVolume(true)
    check(again.normalVolumeDB == -10 && again.lowVolumeNow.bassDB == 0, "switching on takes this volume as normal")
    again.setOutput(uid: "speakers", name: "Speakers", volumeDB: -30)
    check(abs(again.lowVolumeNow.bassDB - 6) < 1e-9, "turning down adds bass", "\(again.lowVolumeNow.bassDB)")
    check(again.responseCurves[0][2] > 3, "the graph shows the added bass")
    again.setOutput(uid: "speakers", name: "Speakers", volumeDB: -4)
    check(again.lowVolumeNow.bassDB == 0, "turning up past normal adds nothing")
    again.setOutput(uid: "monitor", name: "Monitor", volumeDB: nil)
    check(again.volumeDB == nil && again.lowVolumeNow.bassDB == 0, "an output without a volume reading adds nothing")

    again.setRemembersPerOutput(false)
    again.setOutput(uid: "speakers", name: "Speakers", volumeDB: -10)
    again.setGain(9, band: 0)
    again.setOutput(uid: "phones", name: "Headphones", volumeDB: -20)
    check(again.sliderValues[0] == 9, "with remembering off, settings follow you")

    again.deletePreset("Speech")
    check(EQEngineState(defaults: defaults).presets.map(\.name) == ["film"], "a deleted preset stays deleted")
    check(!again.isRunning && !again.isStarting, "presets never started audio")
}
MainActor.assumeIsolated { presetTests() }

// MARK: spectrum
do {
    let analyzer = SpectrumAnalyzer()
    let levels = analyzer.levels(sine(1000, amplitude: 1, count: SpectrumAnalyzer.size), sampleRate: 48000)
    let peak = levels.indices.max { levels[$0] < levels[$1] }!
    check(abs(SpectrumAnalyzer.frequency(ofPoint: peak) - 1000) < 40 && abs(levels[peak]) < 1.6,
          "spectrum shows a full-scale 1 kHz tone at 0 dB",
          String(format: "%.0f Hz, %.2f dB", SpectrumAnalyzer.frequency(ofPoint: peak), levels[peak]))
}

print(failures == 0 ? "\nAll tests passed." : "\n\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
