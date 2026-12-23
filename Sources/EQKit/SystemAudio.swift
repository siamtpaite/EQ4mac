import CoreAudio
import EQCore
import Foundation

public struct AudioError: LocalizedError {
    public let message: String
    public var errorDescription: String? { message }
}

/// Small typed wrappers over the Core Audio property API.
enum HAL {
    static func address(_ selector: AudioObjectPropertySelector,
                        _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    static func value<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                         scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, initial: T) -> T? {
        var a = address(selector, scope), result = initial
        var size = UInt32(MemoryLayout<T>.size)
        let status = withUnsafeMutablePointer(to: &result) {
            AudioObjectGetPropertyData(object, &a, 0, nil, &size, $0)
        }
        return status == noErr ? result : nil
    }

    static func string(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        value(object, selector, initial: Optional<Unmanaged<CFString>>.none)??.takeRetainedValue() as String?
    }

    static func channelCount(_ device: AudioObjectID, scope: AudioObjectPropertyScope) -> Int {
        var a = address(kAudioDevicePropertyStreamConfiguration, scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &a, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(device, &a, 0, nil, &size, raw) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    static var defaultOutput: AudioObjectID? {
        let id = value(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice,
                       initial: AudioObjectID(0))
        return id == 0 ? nil : id
    }

    /// Where an output keeps its volume: the main element, or else each stereo channel.
    static func volumeAddresses(_ device: AudioObjectID) -> [AudioObjectPropertyAddress] {
        let all = (0...2).map {
            AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyVolumeScalar,
                                       mScope: kAudioObjectPropertyScopeOutput, mElement: AudioObjectPropertyElement($0))
        }.filter { address in
            var address = address
            return AudioObjectHasProperty(device, &address)
        }
        return all.first?.mElement == kAudioObjectPropertyElementMain ? [all[0]] : all
    }

    /// The louder channel's volume in dB, so balance doesn't count as turning down.
    ///
    /// Converts the slider position rather than reading the dB property: some
    /// Bluetooth speakers report 0 dB there whatever the volume is.
    static func outputVolumeDB(_ device: AudioObjectID) -> Double? {
        volumeAddresses(device).compactMap { address -> Double? in
            var address = address, value = Float32(0)
            var size = UInt32(MemoryLayout<Float32>.size)
            guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr else { return nil }
            address.mSelector = kAudioDevicePropertyVolumeScalarToDecibels   // converts in place
            let status = AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value)
            return status == noErr && value.isFinite ? Double(value) : nil
        }.max()
    }

    static func processObject(pid: pid_t) -> AudioObjectID? {
        var a = address(kAudioHardwarePropertyTranslatePIDToProcessObject)
        var pid = pid, object = AudioObjectID(0)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a,
                                                UInt32(MemoryLayout<pid_t>.size), &pid, &size, &object)
        return status == noErr && object != 0 ? object : nil
    }

    static func check(_ status: OSStatus, _ what: String) throws {
        guard status != noErr else { return }
        let bytes = [24, 16, 8, 0].map { UInt8((UInt32(bitPattern: status) >> $0) & 0xff) }
        let code = bytes.allSatisfy { $0 >= 32 && $0 < 127 }
            ? "'\(String(decoding: bytes, as: UTF8.self))'" : "\(status)"
        throw AudioError(message: "\(what) failed (Core Audio error \(code)).")
    }
}

/// Captures audio with a Core Audio process tap, runs it through the engine and
/// plays it on the current output device. The tap and the device are joined in a
/// private aggregate device, so one callback sees both on one clock.
public final class SystemAudio: @unchecked Sendable {
    public enum Source {
        /// Everything except this app. The originals are muted only while we are reading.
        case system
        /// One process, processed silently. Used by the self-test.
        case silentTest(pid_t)
    }

    public let processor: Processor
    public let deviceName: String
    public let deviceID: AudioObjectID
    public let latencySeconds: Double

    private var tap = AudioObjectID(kAudioObjectUnknown)
    private var aggregate = AudioObjectID(kAudioObjectUnknown)
    private var ioProc: AudioDeviceIOProcID?
    private let context = UnsafeMutablePointer<EQIOContext>.allocate(capacity: 1)

    public init(source: Source, settings: EQSettings, volumeDrop: Double = 0) throws {
        guard #available(macOS 14.2, *) else { throw AudioError(message: "EQ4mac needs macOS 14.2 or later.") }
        guard let device = HAL.defaultOutput,
              let uid = HAL.string(device, kAudioDevicePropertyDeviceUID) else {
            throw AudioError(message: "No sound output device found.")
        }
        let name = HAL.string(device, kAudioObjectPropertyName) ?? "Output"
        let transport = HAL.value(device, kAudioDevicePropertyTransportType, initial: UInt32(0))
        if transport == kAudioDeviceTransportTypeAggregate {
            throw AudioError(message: "\"\(name)\" is a combined (aggregate or multi-output) device. Pick a single output in Sound settings.")
        }

        let description: CATapDescription
        switch source {
        case .system:
            // Without excluding ourselves we would capture our own output and feed back.
            guard let own = HAL.processObject(pid: getpid()) else {
                throw AudioError(message: "Could not identify this app to Core Audio, so it was not started (it would feed back).")
            }
            description = CATapDescription(stereoGlobalTapButExcludeProcesses: [own])
            description.muteBehavior = .mutedWhenTapped
        case .silentTest(let pid):
            guard let object = HAL.processObject(pid: pid) else {
                throw AudioError(message: "The test tone process is not playing yet.")
            }
            description = CATapDescription(stereoMixdownOfProcesses: [object])
            description.muteBehavior = .muted
        }
        description.name = "EQ4mac"
        description.isPrivate = true

        let deviceRate = HAL.value(device, kAudioDevicePropertyNominalSampleRate, initial: Float64(0)) ?? 0
        let subInputs = HAL.channelCount(device, scope: kAudioObjectPropertyScopeInput)

        var tapID = AudioObjectID(kAudioObjectUnknown)
        try HAL.check(AudioHardwareCreateProcessTap(description, &tapID), "Creating the audio capture")

        var aggregateID = AudioObjectID(kAudioObjectUnknown)
        var procID: AudioDeviceIOProcID?
        var succeeded = false
        defer {
            if !succeeded {
                if let procID { AudioDeviceDestroyIOProcID(aggregateID, procID) }
                if aggregateID != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(aggregateID) }
                AudioHardwareDestroyProcessTap(tapID)
            }
        }

        let configuration: [String: Any] = [
            kAudioAggregateDeviceNameKey: "EQ4mac",
            kAudioAggregateDeviceUIDKey: "eq4mac.aggregate.\(UUID().uuidString)",
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceMainSubDeviceKey: uid,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: uid]],
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: description.uuid.uuidString,
                                               kAudioSubTapDriftCompensationKey: true]],
            kAudioAggregateDeviceTapAutoStartKey: true,
        ]
        try HAL.check(AudioHardwareCreateAggregateDevice(configuration as CFDictionary, &aggregateID),
                      "Connecting the capture to \(name)")

        // The new device takes a moment to publish its streams.
        var inputs = 0, outputs = 0
        for _ in 0..<100 {
            inputs = HAL.channelCount(aggregateID, scope: kAudioObjectPropertyScopeInput)
            outputs = HAL.channelCount(aggregateID, scope: kAudioObjectPropertyScopeOutput)
            if inputs >= subInputs + 2 && outputs > 0 { break }
            usleep(20_000)
        }
        guard inputs >= 2, outputs > 0 else {
            throw AudioError(message: "The capture device for \(name) never became ready.")
        }

        var frames = UInt32(256)
        var frameAddress = HAL.address(kAudioDevicePropertyBufferFrameSize)
        AudioObjectSetPropertyData(aggregateID, &frameAddress, 0, nil, UInt32(MemoryLayout<UInt32>.size), &frames)
        frames = HAL.value(aggregateID, kAudioDevicePropertyBufferFrameSize, initial: frames) ?? frames

        let rate = HAL.value(aggregateID, kAudioDevicePropertyNominalSampleRate, initial: Float64(0)) ?? deviceRate
        guard let processor = Processor(sampleRate: rate > 0 ? rate : 48000) else {
            throw AudioError(message: "Unsupported sample rate.")
        }
        processor.apply(settings, volumeDrop: volumeDrop)

        var stereo: (UInt32, UInt32) = (1, 2)
        var stereoAddress = HAL.address(kAudioDevicePropertyPreferredChannelsForStereo, kAudioObjectPropertyScopeOutput)
        var stereoSize = UInt32(MemoryLayout.size(ofValue: stereo))
        AudioObjectGetPropertyData(device, &stereoAddress, 0, nil, &stereoSize, &stereo)
        let left = min(outputs - 1, max(0, Int(stereo.0) - 1))
        let right = outputs == 1 ? -1 : min(outputs - 1, max(0, Int(stereo.1) - 1))
        var silent: Int32 = 0
        if case .silentTest = source { silent = 1 }
        context.initialize(to: EQIOContext(engine: processor.handle,
                                           inputFirstChannel: Int32(inputs - 2),   // taps come last
                                           outputLeftChannel: Int32(left),
                                           outputRightChannel: Int32(right),
                                           silentOutput: silent))

        try HAL.check(AudioDeviceCreateIOProcID(aggregateID, eq_io_proc, context, &procID), "Registering the audio callback")
        if subInputs > 0, let procID { eq_keep_last_input_streams(aggregateID, procID, 1) }
        try HAL.check(AudioDeviceStart(aggregateID, procID), "Starting audio")

        succeeded = true
        self.processor = processor
        self.deviceName = name
        self.deviceID = device
        self.tap = tapID
        self.aggregate = aggregateID
        self.ioProc = procID
        let deviceLatency = HAL.value(device, kAudioDevicePropertyLatency,
                                      scope: kAudioObjectPropertyScopeOutput, initial: UInt32(0)) ?? 0
        // An estimate: one buffer in, one out, the limiter's look-ahead and the device itself.
        self.latencySeconds = Double(2 * Int(frames) + processor.latencyFrames + Int(deviceLatency)) / processor.sampleRate
    }

    public func stop() {
        if let ioProc {
            AudioDeviceStop(aggregate, ioProc)
            AudioDeviceDestroyIOProcID(aggregate, ioProc)
            self.ioProc = nil
        }
        if aggregate != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(aggregate)
            aggregate = AudioObjectID(kAudioObjectUnknown)
        }
        if tap != kAudioObjectUnknown, #available(macOS 14.2, *) {
            AudioHardwareDestroyProcessTap(tap)
            tap = AudioObjectID(kAudioObjectUnknown)
        }
    }

    deinit {
        stop()
        context.deallocate()
    }
}
