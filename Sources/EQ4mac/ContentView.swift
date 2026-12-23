import AppKit
import EQKit
import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    let state: EQEngineState

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Header(state: state)
            Messages(state: state)
            SpectrumView(state: state).frame(minHeight: 180)
            BandSliders(state: state).frame(minHeight: 220)
            CompressionRow(state: state)
            Footer(state: state)
        }
        .padding(18)
    }
}

private struct Header: View {
    let state: EQEngineState

    var body: some View {
        HStack(spacing: 16) {
            Button {
                state.setPower(!(state.isRunning || state.isStarting))
            } label: {
                Label(state.isRunning ? "EQ is on" : state.isStarting ? "Cancel" : "Turn EQ on", systemImage: "power")
                    .frame(width: 104)
            }
            .buttonStyle(.borderedProminent)
            .tint(state.isRunning ? .green : .accentColor)

            VStack(alignment: .leading, spacing: 1) {
                Text(state.isRunning ? state.deviceName : state.isStarting ? "Starting…" : "Not processing")
                    .font(.callout.weight(.medium))
                Text(state.isRunning
                     ? String(format: "%.1f kHz · about %.0f ms delay", state.sampleRate / 1000, state.latencySeconds * 1000)
                     : state.isStarting ? "If macOS asks to record audio, click Allow"
                     : "Sound plays unchanged")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Spacer()

            Picker("Bands", selection: Binding(get: { state.settings.layout }, set: { state.setLayout($0) })) {
                ForEach(BandLayout.allCases, id: \.self) { Text("\($0.rawValue)").tag($0) }
            }
            .pickerStyle(.segmented).fixedSize()

            Picker("Channels", selection: Binding(get: { state.settings.mode }, set: { state.setMode($0) })) {
                ForEach(ChannelMode.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .fixedSize()

            if state.settings.mode != .stereo {
                Picker("Editing", selection: Binding(get: { state.selectedCurve }, set: { state.selectedCurve = $0 })) {
                    ForEach(Array(state.settings.mode.curveNames.enumerated()), id: \.offset) {
                        Text($0.element).tag($0.offset)
                    }
                }
                .pickerStyle(.segmented).fixedSize()
            }
        }
    }
}

private struct Messages: View {
    let state: EQEngineState

    var body: some View {
        if let error = state.errorMessage {
            banner(error, symbol: "exclamationmark.triangle.fill", colour: .orange) { state.errorMessage = nil }
        }
        if let notice = state.notice {
            banner(notice, symbol: "info.circle.fill", colour: .blue) { state.notice = nil }
        }
        if let name = state.settings.exactName {
            banner("Exact filters from “\(name)” are active. The sliders adjust on top of them.",
                   symbol: "slider.horizontal.3", colour: .purple) { state.removeExactFilters() }
        }
    }

    private func banner(_ text: String, symbol: String, colour: Color, close: @escaping () -> Void) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Image(systemName: symbol).foregroundStyle(colour)
            Text(text).font(.callout).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button(action: close) { Image(systemName: "xmark") }
                .buttonStyle(.plain).accessibilityLabel("Dismiss")
        }
        .padding(8)
        .background(colour.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
    }
}

/// Three stacked layers, so the 60 fps spectrum doesn't redraw the grid text.
struct SpectrumView: View {
    let state: EQEngineState

    var body: some View {
        ZStack {
            GraphGrid()
            SpectrumLayer(state: state)
            CurveLayer(state: state)
        }
        .background(Color(nsColor: .textBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(alignment: .topTrailing) {
            Text("line: your EQ · grey: sound in · blue: sound out")
                .font(.caption2).foregroundStyle(.secondary).padding(6)
        }
        .accessibilityLabel("Equalizer curve and live frequency spectrum")
    }
}

private enum Graph {
    static let range: CGFloat = 24
    static func x(_ i: Int, _ size: CGSize) -> CGFloat {
        size.width * CGFloat(i) / CGFloat(SpectrumAnalyzer.pointCount - 1)
    }
    static func gainY(_ db: CGFloat, _ size: CGSize) -> CGFloat {
        size.height / 2 - db / range * (size.height / 2 - 6)
    }
}

private struct GraphGrid: View {
    var body: some View {
        Canvas { context, size in
            for f in [20.0, 50, 100, 200, 500, 1000, 2000, 5000, 10000, 20000] {
                let px = size.width * log(f / 20) / log(1000)
                context.stroke(Path { $0.move(to: CGPoint(x: px, y: 0)); $0.addLine(to: CGPoint(x: px, y: size.height)) },
                               with: .color(.primary.opacity(0.08)))
                context.draw(Text(BandLayout.label(f)).font(.caption2).foregroundColor(.secondary),
                             at: CGPoint(x: min(max(px, 10), size.width - 12), y: size.height - 8))
            }
            for db in [-18, -12, -6, 0, 6, 12, 18] {
                let py = Graph.gainY(CGFloat(db), size)
                context.stroke(Path { $0.move(to: CGPoint(x: 0, y: py)); $0.addLine(to: CGPoint(x: size.width, y: py)) },
                               with: .color(.primary.opacity(db == 0 ? 0.25 : 0.07)))
                context.draw(Text(db > 0 ? "+\(db)" : "\(db)").font(.caption2).foregroundColor(.secondary),
                             at: CGPoint(x: 14, y: py - 7))
            }
        }
    }
}

private struct SpectrumLayer: View {
    let state: EQEngineState

    var body: some View {
        Canvas { context, size in
            func area(_ levels: [Float]) -> Path {
                Path { path in
                    path.move(to: CGPoint(x: 0, y: size.height))
                    for i in levels.indices {
                        let y = size.height * min(1, max(0, CGFloat(-levels[i]) / 96))
                        path.addLine(to: CGPoint(x: Graph.x(i, size), y: y))
                    }
                    path.addLine(to: CGPoint(x: size.width, y: size.height))
                    path.closeSubpath()
                }
            }
            context.fill(area(state.spectrumBefore), with: .color(.gray.opacity(0.28)))
            context.fill(area(state.spectrumAfter), with: .color(.blue.opacity(0.35)))
        }
    }
}

private struct CurveLayer: View {
    let state: EQEngineState

    var body: some View {
        Canvas { context, size in
            let colours: [Color] = [.primary, .orange]
            for (index, curve) in state.responseCurves.enumerated() {
                let line = Path { path in
                    for i in curve.indices {
                        let point = CGPoint(x: Graph.x(i, size), y: Graph.gainY(CGFloat(curve[i]), size))
                        if i == 0 { path.move(to: point) } else { path.addLine(to: point) }
                    }
                }
                let active = index == state.curveIndex
                context.stroke(line, with: .color(colours[index % 2].opacity(state.settings.bypass ? 0.25 : active ? 1 : 0.55)),
                               lineWidth: active ? 2 : 1.2)
            }
        }
    }
}

private struct BandSliders: View {
    let state: EQEngineState

    var body: some View {
        let values = state.sliderValues
        let frequencies = state.settings.layout.frequencies
        HStack(spacing: values.count > 24 ? 2 : 6) {
            ForEach(Array(frequencies.enumerated()), id: \.offset) { index, frequency in
                VStack(spacing: 4) {
                    Text(format(values[index])).font(.system(size: 9).monospacedDigit())
                        .foregroundStyle(abs(values[index]) < 0.05 ? .tertiary : .primary)
                        .lineLimit(1).minimumScaleFactor(0.7)
                    GainSlider(value: values[index], label: "\(BandLayout.label(frequency)) hertz") {
                        state.setGain($0, band: index)
                    }
                    Text(BandLayout.label(frequency)).font(.system(size: 9)).foregroundStyle(.secondary)
                        .lineLimit(1).minimumScaleFactor(0.6)
                }
                .frame(maxWidth: .infinity)
            }
        }
        .id(state.settings.layout)
    }

    private func format(_ value: Double) -> String {
        abs(value) < 0.05 ? "0" : String(format: "%+.1f", value)
    }
}

/// A vertical slider, centre = 0 dB. Double-click resets it.
private struct GainSlider: View {
    let value: Double
    let label: String
    let change: (Double) -> Void
    private let range: Double = 24

    var body: some View {
        GeometryReader { geometry in
            let height = Double(geometry.size.height), travel: Double = max(1, height - 12)
            let fraction: Double = (value + range) / (2 * range)
            let y: Double = 6 + travel * (1 - fraction)
            ZStack {
                Capsule().fill(Color.primary.opacity(0.1)).frame(width: 4)
                Rectangle().fill(Color.accentColor)
                    .frame(width: 4, height: abs(y - height / 2))
                    .position(x: geometry.size.width / 2, y: (y + height / 2) / 2)
                Rectangle().fill(Color.primary.opacity(0.25)).frame(width: 10, height: 1)
                RoundedRectangle(cornerRadius: 3).fill(Color(nsColor: .controlColor))
                    .overlay(RoundedRectangle(cornerRadius: 3).stroke(Color.primary.opacity(0.35)))
                    .frame(width: min(18, geometry.size.width), height: 10)
                    .position(x: geometry.size.width / 2, y: y)
            }
            .frame(width: geometry.size.width, height: height)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 1).onChanged { drag in
                let position: Double = (Double(drag.location.y) - 6) / travel
                let raw: Double = (1 - position) * 2 * range - range
                let snapped = (min(range, max(-range, raw)) * 10).rounded() / 10
                if snapped != value { change(abs(snapped) < 0.4 ? 0 : snapped) }
            })
            .simultaneousGesture(TapGesture(count: 2).onEnded { change(0) })
        }
        .accessibilityElement()
        .accessibilityLabel(label)
        .accessibilityValue(String(format: "%.1f decibels", value))
        .accessibilityAdjustableAction { change(value + ($0 == .increment ? 0.5 : -0.5)) }
    }
}

private struct CompressionRow: View {
    let state: EQEngineState

    var body: some View {
        HStack(spacing: 12) {
            Picker("Compression", selection: Binding(get: { state.settings.compression },
                                                     set: { state.setCompression($0) })) {
                ForEach(CompressionLevel.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented).fixedSize()
            Text("For films: lifts quiet sound and softens loud sound.")
                .font(.caption).foregroundStyle(.secondary)
            Spacer()
            if state.isRunning && state.settings.compression != .off && !state.settings.bypass {
                Text(String(format: "now %+.1f dB", state.compressorDB))
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            Text("by Siam T. Paite")
                .font(.caption).foregroundStyle(.secondary).fixedSize()
        }
    }
}

private struct Footer: View {
    let state: EQEngineState

    var body: some View {
        HStack(spacing: 18) {
            HStack(spacing: 8) {
                Text("Pre-amp")
                Slider(value: Binding(get: { state.settings.preampDB }, set: { state.setPreamp(($0 * 10).rounded() / 10) }),
                       in: -24...24)
                    .frame(width: 180).accessibilityLabel("Pre-amp gain")
                Text(String(format: "%+.1f dB", state.settings.preampDB)).monospacedDigit().frame(width: 64, alignment: .leading)
            }
            Toggle("Auto-gain", isOn: Binding(get: { state.settings.autoGain }, set: { state.setAutoGain($0) }))
                .help("Turns the volume down as you boost, so louder doesn't pass for better.")
            Toggle("Bypass", isOn: Binding(get: { state.settings.bypass }, set: { state.setBypass($0) }))
            Meters(state: state)
            Spacer()
            Menu("Import") {
                Button("Onto the sliders…") { choose(exact: false) }
                Button("As exact filters…") { choose(exact: true) }
            }
            .fixedSize()
            Button("Reset") { state.reset() }
        }
    }

    private func choose(exact: Bool) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.plainText]
        panel.message = "Choose an AutoEQ or REW text file"
        if panel.runModal() == .OK, let url = panel.url { state.importPreset(url, exact: exact) }
    }
}

private struct Meters: View {
    let state: EQEngineState

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(state.isRunning && state.outputPeakDB > -90
                 ? String(format: "Peak %.0f dB", state.outputPeakDB) : "Peak –")
            Text(state.limiterReductionDB < -0.1
                 ? String(format: "Limiter %.1f dB", state.limiterReductionDB)
                 : state.autoGainDB < -0.1 ? String(format: "Auto %.1f dB", state.autoGainDB) : "Limiter idle")
                .foregroundStyle(state.limiterReductionDB < -3 ? .orange : .secondary)
        }
        .font(.caption.monospacedDigit())
        .frame(width: 96, alignment: .leading)
    }
}
