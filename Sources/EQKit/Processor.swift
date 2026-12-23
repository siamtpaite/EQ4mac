import EQCore
import Foundation

/// Swift handle on the C engine for one sample rate.
public final class Processor {
    public let sampleRate: Double
    let handle: OpaquePointer

    public init?(sampleRate: Double) {
        guard let handle = eq_engine_create(sampleRate) else { return nil }
        self.handle = handle
        self.sampleRate = sampleRate
    }

    deinit { eq_engine_destroy(handle) }

    @discardableResult
    public func apply(_ settings: EQSettings, volumeDrop: Double = 0, solo: Int? = nil) -> Bool {
        let a = settings.filters(curve: 0, sampleRate: sampleRate, volumeDrop: volumeDrop)
        let b = settings.mode == .stereo ? a : settings.filters(curve: 1, sampleRate: sampleRate, volumeDrop: volumeDrop)
        let voice = settings.voiceBoost ? VoiceBoost.filters(sampleRate: sampleRate) : []
        // low-volume mode gives back some headroom so the added bass doesn't hit the limiter
        let preamp = settings.preampDB + (settings.lowVolume ? LowVolume(drop: volumeDrop).trimDB : 0)
        func publish(_ compressor: UnsafePointer<EQCompressor>?) -> Bool {
            eq_engine_set_plan(handle, a, Int32(a.count), b, Int32(b.count),
                               Int32(settings.mode.rawValue), Int32(solo.map { $0 + 1 } ?? 0), pow(10, preamp / 20),
                               settings.bypass ? 1 : 0, settings.autoGain ? 1 : 0, compressor,
                               voice, Int32(voice.count)) == 0
        }
        guard var compressor = settings.compression.compressor else { return publish(nil) }
        return withUnsafePointer(to: &compressor) { publish($0) }
    }

    /// Offline processing, used by the tests.
    public func process(left: [Float], right: [Float]) -> (left: [Float], right: [Float]) {
        var l = left, r = right
        l.withUnsafeMutableBufferPointer { lp in
            r.withUnsafeMutableBufferPointer { rp in
                guard let lb = lp.baseAddress, let rb = rp.baseAddress else { return }
                eq_engine_process(handle, lb, rb, lb, rb, Int32(min(lp.count, rp.count)))
            }
        }
        return (l, r)
    }

    public var latencyFrames: Int { Int(eq_engine_latency_frames(handle)) }

    public func takeStats() -> EQStats { eq_engine_take_stats(handle) }

    public func scope(after: Bool, into buffer: inout [Float]) {
        let count = Int32(buffer.count)
        buffer.withUnsafeMutableBufferPointer {
            eq_engine_read_scope(handle, after ? 1 : 0, $0.baseAddress!, count)
        }
    }
}
