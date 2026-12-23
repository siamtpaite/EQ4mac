import Accelerate
import Foundation

/// Turns the newest samples into levels (dBFS) at log-spaced frequencies.
public final class SpectrumAnalyzer {
    public static let size = 4096
    public static let pointCount = 180
    public static let floorDB: Float = -100

    private let log2n = vDSP_Length(12)
    private let setup: FFTSetup
    private var window = [Float](repeating: 0, count: size)

    public init() {
        setup = vDSP_create_fftsetup(12, FFTRadix(kFFTRadix2))!
        vDSP_hann_window(&window, vDSP_Length(Self.size), Int32(vDSP_HANN_DENORM))
    }

    deinit { vDSP_destroy_fftsetup(setup) }

    public static func frequency(ofPoint i: Int) -> Double {
        20 * pow(1000, Double(i) / Double(pointCount - 1))
    }

    public func levels(_ samples: [Float], sampleRate: Double) -> [Float] {
        precondition(samples.count == Self.size)
        let half = Self.size / 2
        var windowed = [Float](repeating: 0, count: Self.size)
        vDSP_vmul(samples, 1, window, 1, &windowed, 1, vDSP_Length(Self.size))
        var real = [Float](repeating: 0, count: half)
        var imaginary = [Float](repeating: 0, count: half)
        var magnitude = [Float](repeating: 0, count: half)
        real.withUnsafeMutableBufferPointer { rp in
            imaginary.withUnsafeMutableBufferPointer { ip in
                var split = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
                windowed.withUnsafeBufferPointer { wp in
                    wp.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: half) {
                        vDSP_ctoz($0, 2, &split, 1, vDSP_Length(half))
                    }
                }
                vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(kFFTDirection_Forward))
                ip[0] = 0   // packed Nyquist value, not part of bin 0
                vDSP_zvabs(&split, 1, magnitude.withUnsafeMutableBufferPointer { $0.baseAddress! }, 1,
                           vDSP_Length(half))
            }
        }
        // zrip returns 2x the DFT; a Hann window averages 0.5. Full-scale sine = 0 dB.
        let scale = 1 / Float(Self.size) * 2
        let binWidth = sampleRate / Double(Self.size)
        let step = pow(1000, 0.5 / Double(Self.pointCount - 1))
        return (0..<Self.pointCount).map { i in
            let f = Self.frequency(ofPoint: i)
            guard f < sampleRate / 2 else { return Self.floorDB }
            let low = f / step / binWidth, high = f * step / binWidth
            var value: Float
            if high - low < 1 {                       // bass: fewer bins than pixels
                let x = min(Double(half - 2), f / binWidth)
                let k = Int(x), t = Float(x - Double(k))
                value = magnitude[k] * (1 - t) + magnitude[k + 1] * t
            } else {
                let a = max(1, Int(low.rounded(.up))), b = min(half - 1, Int(high))
                value = a <= b ? magnitude[a...b].max()! : magnitude[min(half - 1, a)]
            }
            return max(Self.floorDB, 20 * log10(max(value * scale, 1e-9)))
        }
    }
}
