import Foundation

public struct ImportedPreset: Equatable, Sendable {
    public var name: String
    public var preampDB: Double
    /// Set for parametric files (AutoEQ ParametricEQ/FixedBandEQ, REW filter settings).
    public var filters: [FilterSpec]
    /// Set for AutoEQ GraphicEQ files.
    public var graphic: Curve?
    public var warnings: [String]

    /// The file's shape, sampled finely enough for any slider count to read from.
    public func curve(sampleRate: Double = 48000) -> Curve {
        let frequencies = (0..<241).map { 20 * pow(1000, Double($0) / 240) }
        if let graphic {
            return Curve(frequencies: frequencies, gains: frequencies.map(graphic.value(at:)))
        }
        let biquads = filters.map { $0.biquad(sampleRate: sampleRate) }
        return Curve(frequencies: frequencies, gains: frequencies.map {
            max(-48, min(48, responseDB(of: biquads, at: $0, sampleRate: sampleRate)))
        })
    }
}

public enum ImportError: LocalizedError, Equatable {
    case nothingUsable
    case tooLarge

    public var errorDescription: String? {
        switch self {
        case .nothingUsable:
            return "No EQ filters found. Use an AutoEQ .txt file or REW's \"Export filter settings as text\"."
        case .tooLarge:
            return "That file is too large to be an EQ preset."
        }
    }
}

public enum PresetImporter {
    static let maximumFilters = 64

    public static func load(_ url: URL) throws -> ImportedPreset {
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size < 1_000_000 else { throw ImportError.tooLarge }
        let data = try Data(contentsOf: url)
        let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) ?? ""
        return try parse(text, name: url.deletingPathExtension().lastPathComponent)
    }

    public static func parse(_ text: String, name: String = "Preset") throws -> ImportedPreset {
        var preset = ImportedPreset(name: name, preampDB: 0, filters: [], graphic: nil, warnings: [])
        let lines = text.replacingOccurrences(of: "\u{FEFF}", with: "")
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }

        for line in lines {
            let lower = line.lowercased()
            if lower.hasPrefix("preamp:") {
                if let value = number(line.dropFirst(7).split(separator: " ").first) {
                    preset.preampDB = max(-48, min(24, value))
                }
            } else if lower.hasPrefix("graphiceq:") {
                preset.graphic = graphic(String(line.dropFirst(10)))
            } else if lower.hasPrefix("filter"), let colon = line.firstIndex(of: ":") {
                filter(String(line[line.index(after: colon)...]), line: line, into: &preset)
            }
        }
        guard preset.graphic != nil || !preset.filters.isEmpty else { throw ImportError.nothingUsable }
        return preset
    }

    private static func graphic(_ body: String) -> Curve? {
        var points: [(Double, Double)] = []
        for pair in body.split(separator: ";") {
            let parts = pair.split(whereSeparator: \.isWhitespace)
            guard parts.count == 2, let f = Double(parts[0]), let g = Double(parts[1]),
                  f > 0, f.isFinite, g.isFinite else { continue }
            points.append((f, max(-48, min(48, g))))
        }
        guard points.count >= 2 else { return nil }
        points.sort { $0.0 < $1.0 }
        return Curve(frequencies: points.map(\.0), gains: points.map(\.1))
    }

    private static func filter(_ body: String, line: String, into preset: inout ImportedPreset) {
        let tokens = body.split(whereSeparator: \.isWhitespace).map(String.init)
        guard tokens.count >= 2, tokens[0].uppercased() == "ON" else { return }   // OFF or empty
        let code = tokens[1].uppercased()
        if code == "NONE" { return }

        func value(after key: String) -> Double? {
            guard let i = tokens.firstIndex(where: { $0.caseInsensitiveCompare(key) == .orderedSame }),
                  i + 1 < tokens.count else { return nil }
            return number(Substring(tokens[i + 1]), thousands: key == "Fc")
        }

        let kind: FilterKind
        switch code {
        case "PK", "PA", "PEQ", "MODAL": kind = .peaking
        case "LS", "LSC", "LSQ": kind = .lowShelf
        case "HS", "HSC", "HSQ": kind = .highShelf
        case "LP", "LPQ": kind = .lowPass
        case "HP", "HPQ": kind = .highPass
        case "NO", "NOTCH": kind = .notch
        default:
            preset.warnings.append("Skipped unsupported filter type: \(line)")
            return
        }
        guard let frequency = value(after: "Fc"), frequency > 0, frequency < 96000 else {
            preset.warnings.append("Skipped filter without a usable frequency: \(line)")
            return
        }
        var q = value(after: "Q")
        if q == nil, let octaves = value(after: "Oct"), octaves > 0 {
            let ratio = pow(2, octaves)
            q = ratio.squareRoot() / (ratio - 1)
        }
        let gain = value(after: "Gain") ?? 0
        if kind == .peaking && q == nil {
            preset.warnings.append("Skipped peak filter without a width (Q): \(line)")
            return
        }
        guard preset.filters.count < maximumFilters else {
            preset.warnings.append("Only the first \(maximumFilters) filters were used.")
            return
        }
        preset.filters.append(FilterSpec(kind, frequency: frequency,
                                         gainDB: max(-48, min(48, gain)),
                                         q: max(0.05, min(100, q ?? 0.7071))))
    }

    /// Accepts "63.00", "63,00" (comma-decimal locales) and, for frequencies, "1,000".
    private static func number(_ token: Substring?, thousands: Bool = false) -> Double? {
        guard var s = token.map(String.init) else { return nil }
        if thousands, s.range(of: #"^\d{1,3}(,\d{3})+(\.\d+)?$"#, options: .regularExpression) != nil {
            s = s.replacingOccurrences(of: ",", with: "")
        } else {
            s = s.replacingOccurrences(of: ",", with: ".")
        }
        guard let v = Double(s), v.isFinite else { return nil }
        return v
    }
}
