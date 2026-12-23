import CoreAudio
import Foundation
import Observation
import os

private let log = Logger(subsystem: "local.eq4mac", category: "audio")

/// Everything the UI binds to. Changes are saved and sent to the audio engine.
@MainActor @Observable
public final class EQEngineState {
    public private(set) var settings: EQSettings {
        didSet {
            guard settings != oldValue else { return }
            if settings.mode != oldValue.mode { soloEditing = false }
            save()
            applyToAudio()
            updateResponse()
        }
    }

    public private(set) var isRunning = false
    /// True while waiting for permission or for Core Audio to be set up.
    public private(set) var isStarting = false
    public private(set) var deviceName = ""
    public private(set) var sampleRate = 48000.0 {
        didSet { if sampleRate != oldValue { updateResponse() } }
    }
    /// The EQ's real combined response (dB) per curve, at the spectrum's frequencies.
    public private(set) var responseCurves: [[Float]] = []
    /// The analyzer only runs while something is showing it.
    @ObservationIgnored public var showsSpectrum = true
    public private(set) var latencySeconds = 0.0
    public var errorMessage: String?
    public var notice: String?
    /// Which curve the sliders edit: 0 = left/mid/both, 1 = right/side.
    public var selectedCurve = 0 {
        didSet { if selectedCurve != oldValue && soloEditing { applyToAudio() } }
    }
    /// Plays only the side being edited, to check it by ear. Never saved.
    public var soloEditing = false {
        didSet { if soloEditing != oldValue { applyToAudio() } }
    }
    /// The curve playing on its own, or nil when you hear everything.
    public var soloCurve: Int? { soloEditing && settings.mode != .stereo ? selectedCurve : nil }

    public private(set) var presets: [Preset] = []
    public private(set) var remembersPerOutput = true
    /// The current default output, tracked whether or not the EQ is on.
    public private(set) var outputName = ""
    /// The output's own volume in dB, or nil if it doesn't report one (many monitors).
    public private(set) var volumeDB: Double?
    public private(set) var normalVolumeDB: Double?

    public private(set) var spectrumBefore = [Float](repeating: SpectrumAnalyzer.floorDB, count: SpectrumAnalyzer.pointCount)
    public private(set) var spectrumAfter = [Float](repeating: SpectrumAnalyzer.floorDB, count: SpectrumAnalyzer.pointCount)
    public private(set) var outputPeakDB: Float = -100
    public private(set) var limiterReductionDB: Float = 0
    public private(set) var autoGainDB: Float = 0
    public private(set) var compressorDB: Float = 0

    @ObservationIgnored private var audio: SystemAudio?
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private let analyzer = SpectrumAnalyzer()
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var listeners: [(AudioObjectID, AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []
    @ObservationIgnored private var restartScheduled = false
    @ObservationIgnored private var wantsOn = false
    /// Bumped by every stop, so a late answer from an older start is thrown away.
    @ObservationIgnored private var generation = 0
    /// Core Audio set-up can block for a long time, so it never runs on the UI thread.
    @ObservationIgnored private let audioQueue = DispatchQueue(label: "eq4mac.audio-setup")
    @ObservationIgnored private var tick = 0

    @ObservationIgnored private var outputUID: String?
    @ObservationIgnored private var outputDevice: AudioObjectID?
    @ObservationIgnored private var profiles: [String: EQSettings] = [:]
    @ObservationIgnored private var normalVolumes: [String: Double] = [:]
    @ObservationIgnored private var followingDefault = false
    @ObservationIgnored private var volumeListeners: [(AudioObjectID, AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: "settings"),
           let saved = try? JSONDecoder().decode(EQSettings.self, from: data),
           saved.curves.count == 2,
           saved.curves.allSatisfy({ !$0.gains.isEmpty && $0.gains.count == $0.frequencies.count }) {
            settings = saved
        } else {
            settings = EQSettings()
        }
        presets = decode([Preset].self, "presets") ?? []
        profiles = decode([String: EQSettings].self, "outputs") ?? [:]
        normalVolumes = decode([String: Double].self, "normalVolumes") ?? [:]
        remembersPerOutput = defaults.object(forKey: "perOutput") as? Bool ?? true
        updateResponse()
    }

    private func decode<T: Decodable>(_ type: T.Type, _ key: String) -> T? {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(type, from: $0) }
    }

    private func store<T: Encodable>(_ value: T, _ key: String) {
        if let data = try? JSONEncoder().encode(value) { defaults.set(data, forKey: key) }
    }

    /// How far the volume is below the level the listener calls normal.
    private var volumeDrop: Double {
        guard let volumeDB, let normalVolumeDB else { return 0 }
        return max(0, normalVolumeDB - volumeDB)
    }

    public var lowVolumeNow: LowVolume { LowVolume(drop: volumeDrop) }

    private func applyToAudio() {
        // while switching outputs, the new output's settings mustn't reach the old one
        guard let audio, outputDevice == nil || audio.deviceID == outputDevice else { return }
        audio.processor.apply(settings, volumeDrop: volumeDrop, solo: soloCurve)
    }

    private func updateResponse() {
        let indices = settings.mode == .stereo ? [0] : [0, 1]
        responseCurves = indices.map { index in
            let filters = settings.filters(curve: index, sampleRate: sampleRate, volumeDrop: volumeDrop)
            return (0..<SpectrumAnalyzer.pointCount).map {
                Float(responseDB(of: filters, at: SpectrumAnalyzer.frequency(ofPoint: $0), sampleRate: sampleRate))
            }
        }
    }

    public var wasOnAtQuit: Bool { defaults.bool(forKey: "wasOn") }

    /// The power switch. Unlike quitting, this is remembered for next launch.
    public func setPower(_ on: Bool) {
        wantsOn = on
        defaults.set(on, forKey: "wasOn")
        if on {
            errorMessage = nil
            start()
        } else {
            soloEditing = false
            stop()
        }
    }

    /// Sample data for rendering the window without touching audio.
    public func showPreview(before: [Float], after: [Float]) {
        spectrumBefore = before
        spectrumAfter = after
    }

    private func save() {
        store(settings, "settings")
        if remembersPerOutput, let uid = outputUID {
            profiles[uid] = settings
            store(profiles, "outputs")
        }
    }

    // MARK: - Presets

    /// The saved preset that matches what you're hearing, if any.
    public var activePresetName: String? {
        presets.first { $0.settings.sound == settings.sound }?.name
    }

    /// Saving under an existing name replaces that preset.
    public func savePreset(_ name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        let preset = Preset(name: name, settings: settings.sound)
        if let i = presets.firstIndex(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
            presets[i] = preset
        } else {
            presets.append(preset)
            presets.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }
        store(presets, "presets")
    }

    public func applyPreset(_ name: String) {
        guard let preset = presets.first(where: { $0.name == name }) else { return }
        var next = preset.settings
        next.bypass = settings.bypass
        soloEditing = false
        if next.mode == .stereo { selectedCurve = 0 }
        if next.lowVolume { rememberNormalVolumeIfUnset() }
        settings = next
        notice = nil
    }

    public func deletePreset(_ name: String) {
        presets.removeAll { $0.name == name }
        store(presets, "presets")
    }

    // MARK: - Outputs

    public func setRemembersPerOutput(_ on: Bool) {
        remembersPerOutput = on
        defaults.set(on, forKey: "perOutput")
        if on { save() }
    }

    /// Called when the default output (or its volume) is first seen or changes.
    public func setOutput(uid: String, name: String, volumeDB: Double?) {
        let changed = uid != outputUID
        outputName = name
        if changed {
            // nil on the very first run, or after updating from a version without this
            let previous = defaults.string(forKey: "lastOutput")
            outputUID = uid
            defaults.set(uid, forKey: "lastOutput")
            normalVolumeDB = normalVolumes[uid]
            soloEditing = false
            self.volumeDB = volumeDB
            if remembersPerOutput, let previous, previous != uid {
                if let saved = profiles[uid] {
                    var next = saved
                    next.bypass = settings.bypass
                    settings = next
                } else if settings.sound != settings.forNewOutput.sound {
                    settings = settings.forNewOutput
                    notice = "First time on “\(name)”, so it starts flat. Your other outputs keep their settings."
                }
                if settings.mode == .stereo { selectedCurve = 0 }
            }
            save()
        } else if self.volumeDB != volumeDB {
            self.volumeDB = volumeDB
        } else {
            return
        }
        if settings.lowVolume { rememberNormalVolumeIfUnset() }
        applyToAudio()
        updateResponse()
    }

    private func rememberNormalVolumeIfUnset() {
        if normalVolumeDB == nil { setNormalVolume() }
    }

    /// Takes the current volume as "normal": low-volume mode adds nothing at or above it.
    public func setNormalVolume() {
        guard let uid = outputUID, let volumeDB else { return }
        normalVolumeDB = volumeDB
        normalVolumes[uid] = volumeDB
        store(normalVolumes, "normalVolumes")
        applyToAudio()
        updateResponse()
    }

    public func setVoiceBoost(_ on: Bool) { settings.voiceBoost = on }

    public func setLowVolume(_ on: Bool) {
        if on { rememberNormalVolumeIfUnset() }
        settings.lowVolume = on
    }

    /// Watches which output is in use and how loud it is. Only reads; needs no permission.
    public func followOutputDevice() {
        if !followingDefault {
            followingDefault = true
            var address = HAL.address(kAudioHardwarePropertyDefaultOutputDevice)
            AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.readOutput() }
            }
        }
        readOutput()
    }

    public func readOutput() {
        guard followingDefault, let device = HAL.defaultOutput,
              let uid = HAL.string(device, kAudioDevicePropertyDeviceUID) else { return }
        if device != outputDevice {
            for (object, address, block) in volumeListeners {
                var address = address
                AudioObjectRemovePropertyListenerBlock(object, &address, .main, block)
            }
            volumeListeners = []
            outputDevice = device
            for var address in HAL.volumeAddresses(device) {
                let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                    MainActor.assumeIsolated { self?.readOutput() }
                }
                if AudioObjectAddPropertyListenerBlock(device, &address, .main, block) == noErr {
                    volumeListeners.append((device, address, block))
                }
            }
        }
        setOutput(uid: uid, name: HAL.string(device, kAudioObjectPropertyName) ?? "Output",
                  volumeDB: HAL.outputVolumeDB(device))
    }

    // MARK: - Editing

    public var curveIndex: Int { settings.mode == .stereo ? 0 : selectedCurve }
    public var sliderValues: [Double] { settings.curves[curveIndex].values(for: settings.layout) }

    public func setGain(_ gain: Double, band: Int) {
        var values = sliderValues
        guard values.indices.contains(band) else { return }
        values[band] = min(24, max(-24, gain))
        settings.curves[curveIndex] = Curve(frequencies: settings.layout.frequencies, gains: values)
        if curveIndex == 1 { settings.secondCurveEdited = true }
    }

    public func setLayout(_ layout: BandLayout) { settings.layout = layout }

    public func setMode(_ mode: ChannelMode) {
        var next = settings
        if settings.mode == .stereo && mode != .stereo && !next.secondCurveEdited {
            next.curves[1] = next.curves[0]
        }
        next.mode = mode
        settings = next
        selectedCurve = 0
    }

    public func setPreamp(_ db: Double) { settings.preampDB = min(24, max(-24, db)) }
    public func setAutoGain(_ on: Bool) { settings.autoGain = on }
    public func setBypass(_ on: Bool) { settings.bypass = on }
    public func setCompression(_ level: CompressionLevel) { settings.compression = level }

    public func reset() {
        soloEditing = false
        var next = settings
        next.curves = [.flat, .flat]
        next.secondCurveEdited = false
        next.preampDB = 0
        next.compression = .off
        next.voiceBoost = false
        next.lowVolume = false
        next.exactFilters = []
        next.exactName = nil
        settings = next
        notice = nil
    }

    public func removeExactFilters() {
        var next = settings
        next.exactFilters = []
        next.exactName = nil
        settings = next
    }

    /// `exact` keeps a parametric file's own filters; otherwise its shape is put on the sliders.
    public func importPreset(_ url: URL, exact: Bool) {
        do {
            let preset = try PresetImporter.load(url)
            var next = settings
            var messages = preset.warnings
            next.preampDB = min(24, max(-24, preset.preampDB))
            if exact && !preset.filters.isEmpty {
                next.exactFilters = preset.filters
                next.exactName = preset.name
                next.curves = [.flat, .flat]
                next.secondCurveEdited = false
            } else {
                let curve = preset.curve(sampleRate: sampleRate)
                next.curves[curveIndex] = curve
                if curveIndex == 1 { next.secondCurveEdited = true }
                next.exactFilters = []
                next.exactName = nil
                let shown = Curve(frequencies: next.layout.frequencies, gains: curve.values(for: next.layout))
                let worst = curve.frequencies.indices
                    .map { abs(shown.value(at: curve.frequencies[$0]) - curve.gains[$0]) }.max() ?? 0
                if worst > 1.5 {
                    messages.append(String(format: "%d sliders can't follow every detail of this file (up to %.1f dB off).", next.layout.rawValue, worst)
                                    + (preset.filters.isEmpty ? "" : " Import with exact filters to avoid that."))
                }
                if exact { messages.append("This file has no parametric filters, so it went onto the sliders.") }
            }
            settings = next
            notice = messages.isEmpty ? "Loaded \(preset.name)." : messages.joined(separator: "\n")
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Audio

    private func start(attempt: Int = 0) {
        guard audio == nil, !isStarting else { return }
        let ticket = generation
        switch CapturePermission.status {
        case .granted:
            break
        case .denied:
            return giveUp("macOS is blocking EQ4mac from system audio. Allow it under System Settings → Privacy & Security → Screen & System Audio Recording, then turn the EQ on again.")
        case .undecided:
            // Touch nothing in Core Audio until the user has answered.
            isStarting = true
            CapturePermission.request { granted in
                DispatchQueue.main.async { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self, ticket == self.generation else { return }
                        self.isStarting = false
                        if granted {
                            self.start()
                        } else {
                            self.giveUp("EQ4mac wasn't allowed to record system audio, so the EQ stayed off. Turn it on to be asked again.")
                        }
                    }
                }
            }
            return
        }
        isStarting = true
        let initial = settings, drop = volumeDrop
        audioQueue.async {
            let result = Result { try SystemAudio(source: .system, settings: initial, volumeDrop: drop) }
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated { self?.finishStart(result, ticket: ticket, attempt: attempt) }
            }
        }
    }

    private func giveUp(_ message: String) {
        wantsOn = false
        defaults.set(false, forKey: "wasOn")
        errorMessage = message
    }

    private func finishStart(_ result: Result<SystemAudio, Error>, ticket: Int, attempt: Int) {
        guard ticket == generation, wantsOn else {
            if case .success(let stale) = result { audioQueue.async { stale.stop() } }
            return
        }
        isStarting = false
        switch result {
        case .success(let audio):
            self.audio = audio
            applyToAudio()   // settings may have changed while we were starting
            isRunning = true
            errorMessage = nil
            deviceName = audio.deviceName
            sampleRate = audio.processor.sampleRate
            latencySeconds = audio.latencySeconds
            installListeners(device: audio.deviceID)
            log.notice("started on \(audio.deviceName, privacy: .public) at \(Int(audio.processor.sampleRate)) Hz")
            let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            }
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
            if HAL.defaultOutput != audio.deviceID { restart() }
        case .failure(let error):
            log.error("start failed: \(error.localizedDescription, privacy: .public)")
            if attempt > 0 && attempt < 4 {
                restart(attempt: attempt + 1)
            } else {
                giveUp(error.localizedDescription)
            }
        }
    }

    public func stop() {
        generation += 1
        isStarting = false
        timer?.invalidate()
        timer = nil
        removeListeners()
        if let audio {
            // never make the UI wait on the audio service
            audioQueue.async { audio.stop() }
        }
        audio = nil
        isRunning = false
        spectrumBefore = .init(repeating: SpectrumAnalyzer.floorDB, count: SpectrumAnalyzer.pointCount)
        spectrumAfter = spectrumBefore
        outputPeakDB = -100
        limiterReductionDB = 0
        autoGainDB = 0
        compressorDB = 0
    }

    /// For quitting: stop, and give the audio service a moment to finish. If it is
    /// slow, exiting releases the capture anyway.
    public func shutDown() {
        stop()
        let done = DispatchSemaphore(value: 0)
        audioQueue.async { done.signal() }
        _ = done.wait(timeout: .now() + 2)
    }

    /// Rebuilds after the output device or sample rate changes, after sleep, or if
    /// the audio service restarts. A device that just appeared can need a few tries.
    public func restart(attempt: Int = 0) {
        guard wantsOn, !restartScheduled else { return }
        restartScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + (attempt == 0 ? 0.4 : 1.0)) { [weak self] in
            guard let self else { return }
            restartScheduled = false
            // the user may have switched it off while we were waiting
            guard wantsOn else { return }
            stop()
            start(attempt: max(1, attempt))
        }
    }

    private func refresh() {
        guard let audio else { return }
        tick += 1
        var samples = [Float](repeating: 0, count: SpectrumAnalyzer.size)
        for after in showsSpectrum ? [false, true] : [] {
            audio.processor.scope(after: after, into: &samples)
            let fresh = analyzer.levels(samples, sampleRate: sampleRate)
            // fast rise, slow fall; assign only on change so silence costs no redraws
            let old = after ? spectrumAfter : spectrumBefore
            let next = zip(old, fresh).map { max($1, $0 - 1.2) }
            if next != old {
                if after { spectrumAfter = next } else { spectrumBefore = next }
            }
        }
        // meters are text, so they update 10 times a second
        guard tick % 6 == 0 else { return }
        let stats = audio.processor.takeStats()
        let peak = max(20 * log10(max(stats.outputPeak, 1e-5)), outputPeakDB - 3).rounded()
        let reduction = (min(20 * log10(max(stats.limiterGain, 1e-5)), limiterReductionDB + 1.2) * 10).rounded() / 10
        let loudness = (20 * log10(max(stats.autoGain, 1e-5)) * 10).rounded() / 10
        if peak != outputPeakDB { outputPeakDB = peak }
        if reduction != limiterReductionDB { limiterReductionDB = min(0, reduction) }
        if loudness != autoGainDB { autoGainDB = loudness }
        let squeeze = (stats.compressorDB * 2).rounded() / 2
        if squeeze != compressorDB { compressorDB = squeeze }
    }

    private func installListeners(device: AudioObjectID) {
        let system = AudioObjectID(kAudioObjectSystemObject)
        let watched: [(AudioObjectID, AudioObjectPropertySelector)] = [
            (system, kAudioHardwarePropertyDefaultOutputDevice),
            (system, kAudioHardwarePropertyServiceRestarted),
            (device, kAudioDevicePropertyNominalSampleRate),
            (device, kAudioDevicePropertyDeviceIsAlive),
        ]
        for (object, selector) in watched {
            var address = HAL.address(selector)
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                MainActor.assumeIsolated { self?.restart() }
            }
            if AudioObjectAddPropertyListenerBlock(object, &address, .main, block) == noErr {
                listeners.append((object, address, block))
            }
        }
    }

    private func removeListeners() {
        for (object, address, block) in listeners {
            var address = address
            AudioObjectRemovePropertyListenerBlock(object, &address, .main, block)
        }
        listeners = []
    }
}
