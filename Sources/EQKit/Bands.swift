import EQCore
import Foundation

/// Evenly spaced (on a musical/log scale) bands from 20 Hz to 20 kHz.
/// These are deliberately not called "ISO": the ISO third-octave set has 31 bands.
public enum BandLayout: Int, Codable, CaseIterable, Sendable {
    case twelve = 12, twentyFour = 24, thirtySix = 36

    public var frequencies: [Double] {
        let n = rawValue
        return (0..<n).map { 20 * pow(1000, Double($0) / Double(n - 1)) }
    }

    public var spacingInOctaves: Double { log2(1000) / Double(rawValue - 1) }

    /// The filter behind one slider. Two corrections to the textbook width, both
    /// measured (see the tests): 0.55x the spacing-matched Q so there are no dips
    /// between bands, and sin(w)/w to undo the narrowing that digital filters
    /// suffer near the top of the range.
    public func filter(at frequency: Double, gainDB: Double, sampleRate: Double) -> EQBiquad {
        let ratio = pow(2, spacingInOctaves)
        let matched = ratio.squareRoot() / (ratio - 1)
        let w = 2 * Double.pi * frequency / sampleRate
        return FilterSpec(.peaking, frequency: frequency, gainDB: gainDB, q: matched * 0.55 * sin(w) / w)
            .biquad(sampleRate: sampleRate)
    }

    public static func label(_ frequency: Double) -> String {
        if frequency < 999.5 { return String(format: "%.0f", frequency) }
        let k = frequency / 1000
        return String(format: k < 9.95 ? "%.1fk" : "%.0fk", k)
    }
}

/// The shape the user asked for, kept independent of how many sliders are showing
/// so that switching 12/24/36 does not destroy it.
public struct Curve: Codable, Equatable, Sendable {
    public private(set) var frequencies: [Double]
    public private(set) var gains: [Double]

    public static let flat = Curve(frequencies: [20, 20000], gains: [0, 0])

    public init(frequencies: [Double], gains: [Double]) {
        precondition(frequencies.count == gains.count && !frequencies.isEmpty)
        self.frequencies = frequencies
        self.gains = gains
    }

    public var isFlat: Bool { gains.allSatisfy { abs($0) < 1e-9 } }

    /// Straight-line interpolation on a log-frequency axis, held flat past the ends.
    public func value(at frequency: Double) -> Double {
        if frequency <= frequencies[0] { return gains[0] }
        guard let upper = frequencies.firstIndex(where: { $0 >= frequency }) else { return gains.last! }
        if upper == 0 { return gains[0] }
        let f0 = frequencies[upper - 1], f1 = frequencies[upper]
        if f1 <= f0 { return gains[upper] }
        let t = log(frequency / f0) / log(f1 / f0)
        return gains[upper - 1] + (gains[upper] - gains[upper - 1]) * t
    }

    public func values(for layout: BandLayout) -> [Double] {
        let target = layout.frequencies
        if target == frequencies { return gains }
        return target.map(value(at:))
    }
}
