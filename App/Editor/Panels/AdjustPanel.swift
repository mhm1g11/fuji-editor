import EditModel
import SwiftUI

struct AdjustPanel: View {
    @Bindable var model: EditorModel
    @State private var group = Group.light
    @State private var color = MixerColor.red

    enum Group: String, CaseIterable {
        case light, color, curve, curveSliders, mixer, grading, effects, detail, calibration

        var title: String { self == .curveSliders ? "Curve sliders" : rawValue.capitalized }

        var parameters: [Parameter] {
            switch self {
            case .light: [.exposure, .contrast, .highlights, .shadows, .whites, .blacks]
            case .color: [.temperature, .tint, .vibrance, .saturation]
            case .effects: [.texture, .clarity, .dehaze, .vignette, .grain, .grainSize, .grainRoughness]
            case .detail: [.sharpening, .sharpeningMask, .noiseReduction]
            case .calibration: [.calibrationShadowTint, .calibrationRedHue, .calibrationRedSaturation, .calibrationGreenHue,
                                .calibrationGreenSaturation, .calibrationBlueHue, .calibrationBlueSaturation]
            case .grading: [.shadowTintAmount, .shadowTintHue, .midtoneTintAmount, .midtoneTintHue,
                            .highlightTintAmount, .highlightTintHue]
            case .curveSliders: [.curveHighlights, .curveLights, .curveDarks, .curveShadows]
            case .curve, .mixer: []
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            ChipRow(choices: Group.allCases, selection: $group) { $0.title }
            if group == .curve {
                CurveEditor(model: model)
            } else {
                ScrollView {
                    VStack(spacing: 2) {
                        if group == .mixer {
                            colors
                            ForEach([("Hue", color.hue), ("Saturation", color.saturation), ("Luminance", color.luminance)],
                                    id: \.0) { title, parameter in
                                ValueSlider(title: title, value: Binding(get: { model.settings.values[parameter] },
                                                                         set: { model.settings.values[parameter] = $0 }),
                                            range: parameter.range, format: "%+.0f", onCommit: model.commit)
                            }
                        }
                        ParameterSliders(parameters: group.parameters, values: $model.settings.values, onCommit: model.commit)
                    }
                    .padding(.horizontal)
                }
                .scrollIndicatorsFlash(trigger: group)
                .scrollIndicatorsFlash(onAppear: true)
            }
        }
    }

    private var colors: some View {
        HStack {
            ForEach(MixerColor.allCases) { choice in
                Button { color = choice } label: {
                    Circle().fill(choice.swatch).frame(width: 24, height: 24)
                        .padding(4)
                        .overlay(Circle().stroke(.white, lineWidth: choice == color ? 2 : 0))
                        .frame(maxWidth: .infinity, minHeight: 40)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(choice.rawValue)
            }
        }
    }
}

private extension MixerColor {
    var swatch: Color {
        switch self {
        case .red: .red
        case .orange: .orange
        case .yellow: .yellow
        case .green: .green
        case .aqua: .cyan
        case .blue: .blue
        case .purple: .purple
        case .magenta: Color(red: 1, green: 0.2, blue: 0.8)
        }
    }
}

/// Tap to add a point, drag to move it, and drag it out of the square to remove it.
struct CurveEditor: View {
    @Bindable var model: EditorModel
    @State private var channel = CurveChannel.all
    @State private var active: Int?

    /// Room for the end points.
    private static let inset: CGFloat = 8
    private static let line = [CurvePoint(0, 0), CurvePoint(1, 1)]
    private var points: [CurvePoint] {
        let stored = model.settings.curves[channel]
        return stored.isEmpty ? Self.line : stored
    }
    private var tint: Color {
        switch channel {
        case .all: .white
        case .red: .red
        case .green: .green
        case .blue: .blue
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(CurveChannel.allCases) { choice in
                    Button(choice.rawValue.capitalized) { channel = choice }
                        .buttonStyle(ChipStyle(isSelected: choice == channel))
                }
                Button("Reset") {
                    model.settings.curves[channel] = []
                    model.commit()
                }
                .font(.subheadline)
                .padding(.horizontal, 12)
                .disabled(model.settings.curves[channel].isEmpty)
            }
            GeometryReader { space in
                let size = space.size
                Canvas { context, _ in
                    var context = context
                    context.translateBy(x: Self.inset, y: Self.inset)
                    draw(context, CGSize(width: size.width - 2 * Self.inset, height: size.height - 2 * Self.inset))
                }
                    .background(Color(white: 0.1))
                    .contentShape(.rect)
                    .gesture(DragGesture(minimumDistance: 0)
                        .onChanged { drag($0, in: size) }
                        .onEnded { _ in finish() })
            }
            .accessibilityLabel("Tone curve")
        }
        .padding(.horizontal)
        .padding(.bottom, 8)
    }

    private func draw(_ context: GraphicsContext, _ size: CGSize) {
        var grid = Path()
        for i in 1..<4 {
            let t = CGFloat(i) / 4
            grid.move(to: CGPoint(x: t * size.width, y: 0))
            grid.addLine(to: CGPoint(x: t * size.width, y: size.height))
            grid.move(to: CGPoint(x: 0, y: t * size.height))
            grid.addLine(to: CGPoint(x: size.width, y: t * size.height))
        }
        context.stroke(grid, with: .color(Color(white: 0.25)))
        var curve = Path()
        for i in 0...100 {
            let x = Double(i) / 100
            let p = CGPoint(x: x * size.width, y: (1 - Curves.evaluate(points, at: x)) * size.height)
            if i == 0 { curve.move(to: p) } else { curve.addLine(to: p) }
        }
        context.stroke(curve, with: .color(tint), lineWidth: 2)
        for point in points {
            let centre = CGPoint(x: point.x * size.width, y: (1 - point.y) * size.height)
            context.fill(Path(ellipseIn: CGRect(x: centre.x - 5, y: centre.y - 5, width: 10, height: 10)), with: .color(tint))
        }
    }

    private func drag(_ value: DragGesture.Value, in size: CGSize) {
        var list = points
        let x = (value.location.x - Self.inset) / (size.width - 2 * Self.inset)
        let y = 1 - (value.location.y - Self.inset) / (size.height - 2 * Self.inset)
        if active == nil {
            let near = list.indices.min { abs(list[$0].x - x) < abs(list[$1].x - x) }
            if let near, abs(list[near].x - x) * size.width < 24 {
                active = near
            } else {
                guard x > 0, x < 1 else { return }
                let index = list.firstIndex { $0.x > x } ?? list.count
                list.insert(CurvePoint(x, Curves.evaluate(list, at: x)), at: index)
                active = index
            }
        }
        guard let index = active, list.indices.contains(index) else { return }
        let isEnd = index == 0 || index == list.count - 1
        if !isEnd, y < -0.2 || y > 1.2 {
            list.remove(at: index)
            active = -1  // nothing more to move in this gesture
        } else {
            let low = index == 0 ? 0 : list[index - 1].x + 0.02
            let high = index == list.count - 1 ? 1 : list[index + 1].x - 0.02
            list[index] = CurvePoint(min(max(x, low), max(low, high)), min(max(y, 0), 1))
        }
        model.settings.curves[channel] = list == Self.line ? [] : list
    }

    private func finish() {
        active = nil
        model.commit()
    }
}
