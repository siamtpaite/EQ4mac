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

/// Lifts the range that makes speech clear. The engine applies it to the centre only.
public enum VoiceBoost {
    public static func filters(sampleRate: Double) -> [EQBiquad] {
        [FilterSpec(.peaking, frequency: 2500, gainDB: 5, q: 0.8),
         FilterSpec(.peaking, frequency: 1200, gainDB: 1.5, q: 1)]
            .map { $0.biquad(sampleRate: sampleRate) }
    }
}

/// Ears lose bass, and a little treble, at low levels. This says how much to add
/// back when the volume is `drop` dB below the listener's normal level. The slopes
/// are approximations of the ISO 226 equal-loudness curves, held back at the ends.
public struct LowVolume: Equatable, Sendable {
    public let bassDB: Double
    public let trebleDB: Double
    /// Turns everything down by half the bass lift, to keep the limiter out of it.
    public var trimDB: Double { -bassDB / 2 }

    public init(drop: Double) {
        let drop = drop.isFinite ? max(0, drop) : 0
        bassDB = min(9, 0.3 * drop)
        trebleDB = min(3, 0.1 * drop)
    }

    public func filters(sampleRate: Double) -> [EQBiquad] {
        [FilterSpec(.lowShelf, frequency: 120, gainDB: bassDB),
         FilterSpec(.highShelf, frequency: 8000, gainDB: trebleDB)]
            .map { $0.biquad(sampleRate: sampleRate) }
    }
}

public struct Preset: Codable, Equatable, Sendable {
    public var name: String
    public var settings: EQSettings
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

    private var voiceBoostOn: Bool?
    public var voiceBoost: Bool {
        get { voiceBoostOn ?? false }
        set { voiceBoostOn = newValue ? true : nil }
    }
    private var lowVolumeOn: Bool?
    public var lowVolume: Bool {
        get { lowVolumeOn ?? false }
        set { lowVolumeOn = newValue ? true : nil }
    }

    public init() {}

    /// What a preset stores: everything except the momentary bypass switch.
    public var sound: EQSettings {
        var copy = self
        copy.bypass = false
        return copy
    }

    /// For an output never used before: flat, so one speaker's bass boost doesn't
    /// land on headphones. Band count and auto-gain carry over.
    public var forNewOutput: EQSettings {
        var fresh = EQSettings()
        fresh.layout = layout
        fresh.autoGain = autoGain
        fresh.bypass = bypass
        return fresh
    }

    /// The filters for one curve (0 = left/mid/both, 1 = right/side).
    public func filters(curve index: Int, sampleRate: Double, volumeDrop: Double = 0) -> [EQBiquad] {
        let sliders = curves[index].values(for: layout)
        let gains = GainSolver.filterGains(sliders: sliders, layout: layout, sampleRate: sampleRate)
        let bands = zip(layout.frequencies, gains).map {
            layout.filter(at: $0, gainDB: $1, sampleRate: sampleRate)
        }
        // present even at 0 dB, so turning the volume never changes the filter count
        let loudness = lowVolume ? LowVolume(drop: volumeDrop).filters(sampleRate: sampleRate) : []
        return exactFilters.map { $0.biquad(sampleRate: sampleRate) } + bands + loudness
    }
}
