import EQCore
import Foundation

public enum ChannelMode: Int, Codable, CaseIterable, Sendable {
    case stereo = 0, leftRight = 1, midSide = 2

    public var title: String {
        switch self {
        case .stereo: return "Stereo"
        case .leftRight: return "Left / Right"
        case .midSide: return "Mid / Side"
        }
    }

    public var curveNames: [String] {
        switch self {
        case .stereo: return ["Both"]
        case .leftRight: return ["Left", "Right"]
        case .midSide: return ["Mid", "Side"]
        }
    }
}

/// "Night mode" for films: lifts quiet sound and softens loud sound.
public enum CompressionLevel: Int, Codable, CaseIterable, Sendable {
    case off = 0, light, medium, strong

    public var title: String {
        switch self {
        case .off: return "Off"
        case .light: return "Light"
        case .medium: return "Medium"
        case .strong: return "Strong"
        }
    }

    /// Film dialogue usually sits around -27, which every level leaves almost alone.
    public var compressor: EQCompressor? {
        func make(_ quiet: Double, _ loud: Double, _ lift: Double, _ cut: Double, _ maxLift: Double) -> EQCompressor {
            EQCompressor(quietBelow: quiet, loudAbove: loud, liftRatio: lift, cutRatio: cut,
                         maxLift: maxLift, floor: -65)
        }
        switch self {
        case .off: return nil
        case .light: return make(-32, -20, 1.5, 2, 6)
        case .medium: return make(-30, -22, 2, 3, 10)
        case .strong: return make(-27, -24, 3, 6, 15)
        }
    }
}

public struct EQSettings: Codable, Equatable, Sendable {
    public var layout: BandLayout = .twelve
    public var mode: ChannelMode = .stereo
    public var curves: [Curve] = [.flat, .flat]
    public var secondCurveEdited = false
    public var preampDB: Double = 0
    public var autoGain = false
    public var bypass = false
    public var exactFilters: [FilterSpec] = []
    public var exactName: String?
    // optional, so settings saved by an earlier version still load
    private var compressionLevel: CompressionLevel?
    public var compression: CompressionLevel {
        get { compressionLevel ?? .off }
        set { compressionLevel = newValue == .off ? nil : newValue }
    }

    public init() {}

    /// The filters for one curve (0 = left/mid/both, 1 = right/side).
    public func filters(curve index: Int, sampleRate: Double) -> [EQBiquad] {
        let sliders = curves[index].values(for: layout)
        let gains = GainSolver.filterGains(sliders: sliders, layout: layout, sampleRate: sampleRate)
        let bands = zip(layout.frequencies, gains).map {
            layout.filter(at: $0, gainDB: $1, sampleRate: sampleRate)
        }
        return exactFilters.map { $0.biquad(sampleRate: sampleRate) } + bands
    }
}
