import EQCore
import Foundation

public enum FilterKind: String, Codable, Sendable {
    case peaking, lowShelf, highShelf, lowPass, highPass, notch
}

public struct FilterSpec: Codable, Equatable, Sendable {
    public var kind: FilterKind
    public var frequency: Double
    public var gainDB: Double
    public var q: Double

    public init(_ kind: FilterKind, frequency: Double, gainDB: Double = 0, q: Double = 0.7071) {
        self.kind = kind
        self.frequency = frequency
        self.gainDB = gainDB
        self.q = q
    }

    /// Standard "Audio EQ Cookbook" (RBJ) biquads. Filters too close to the sample
    /// rate's ceiling become a straight wire instead of turning unstable.
    public func biquad(sampleRate: Double) -> EQBiquad {
        let unity = EQBiquad(b0: 1, b1: 0, b2: 0, a1: 0, a2: 0)
        guard frequency > 0, frequency < 0.49 * sampleRate, q > 0 else { return unity }
        let w = 2 * Double.pi * frequency / sampleRate
        let c = cos(w), alpha = sin(w) / (2 * q)
        let a = pow(10, gainDB / 40)
        let b0, b1, b2, a0, a1, a2: Double
        switch kind {
        case .peaking:
            (b0, b1, b2) = (1 + alpha * a, -2 * c, 1 - alpha * a)
            (a0, a1, a2) = (1 + alpha / a, -2 * c, 1 - alpha / a)
        case .lowShelf:
            let s = 2 * a.squareRoot() * alpha
            b0 = a * ((a + 1) - (a - 1) * c + s)
            b1 = 2 * a * ((a - 1) - (a + 1) * c)
            b2 = a * ((a + 1) - (a - 1) * c - s)
            a0 = (a + 1) + (a - 1) * c + s
            a1 = -2 * ((a - 1) + (a + 1) * c)
            a2 = (a + 1) + (a - 1) * c - s
        case .highShelf:
            let s = 2 * a.squareRoot() * alpha
            b0 = a * ((a + 1) + (a - 1) * c + s)
            b1 = -2 * a * ((a - 1) + (a + 1) * c)
            b2 = a * ((a + 1) + (a - 1) * c - s)
            a0 = (a + 1) - (a - 1) * c + s
            a1 = 2 * ((a - 1) - (a + 1) * c)
            a2 = (a + 1) - (a - 1) * c - s
        case .lowPass:
            (b0, b1, b2) = ((1 - c) / 2, 1 - c, (1 - c) / 2)
            (a0, a1, a2) = (1 + alpha, -2 * c, 1 - alpha)
        case .highPass:
            (b0, b1, b2) = ((1 + c) / 2, -(1 + c), (1 + c) / 2)
            (a0, a1, a2) = (1 + alpha, -2 * c, 1 - alpha)
        case .notch:
            (b0, b1, b2) = (1, -2 * c, 1)
            (a0, a1, a2) = (1 + alpha, -2 * c, 1 - alpha)
        }
        return EQBiquad(b0: b0 / a0, b1: b1 / a0, b2: b2 / a0, a1: a1 / a0, a2: a2 / a0)
    }
}

public extension EQBiquad {
    /// Level change in dB that this filter applies at `frequency`.
    func magnitudeDB(at frequency: Double, sampleRate: Double) -> Double {
        let w = 2 * Double.pi * frequency / sampleRate
        let c1 = cos(w), s1 = sin(w), c2 = cos(2 * w), s2 = sin(2 * w)
        let nr = b0 + b1 * c1 + b2 * c2, ni = -(b1 * s1 + b2 * s2)
        let dr = 1 + a1 * c1 + a2 * c2, di = -(a1 * s1 + a2 * s2)
        let power = (nr * nr + ni * ni) / max(dr * dr + di * di, 1e-300)
        return 10 * log10(max(power, 1e-30))
    }
}

public func responseDB(of filters: [EQBiquad], at frequency: Double, sampleRate: Double) -> Double {
    filters.reduce(0) { $0 + $1.magnitudeDB(at: frequency, sampleRate: sampleRate) }
}
