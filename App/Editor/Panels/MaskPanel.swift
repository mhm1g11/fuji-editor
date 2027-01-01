import EditModel
import SwiftUI

struct MaskPanel: View {
    @Bindable var model: EditorModel

    var body: some View {
        VStack(spacing: 4) {
            masks
            if model.selectedMaskIndex != nil {
                Picker("Mode", selection: $model.isPainting) {
                    Text("Brush").tag(true)
                    Text("Adjust").tag(false)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)
                ScrollView {
                    VStack(spacing: 2) {
                        if model.isPainting { brush } else {
                            ParameterSliders(parameters: Parameter.local, values: values, onCommit: model.commit)
                        }
                    }
                    .padding(.horizontal)
                }
            } else {
                Spacer()
                Text("Add a mask, or paint on the photo.").foregroundStyle(.secondary).font(.subheadline)
                Spacer()
            }
        }
    }

    /// Looks the mask up each time, because undo can remove it while a slider is shown.
    private var values: Binding<ParameterValues> {
        Binding(get: { model.selectedMaskIndex.map { model.settings.masks[$0].values } ?? [:] },
                set: { new in if let index = model.selectedMaskIndex { model.settings.masks[index].values = new } })
    }

    private var masks: some View {
        HStack(spacing: 0) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(model.settings.masks) { mask in
                        Button(mask.name) { model.selectedMask = mask.id }
                            .buttonStyle(ChipStyle(isSelected: mask.id == model.selectedMask))
                            .opacity(mask.isVisible ? 1 : 0.5)
                    }
                    Button("Add mask", systemImage: "plus") { model.addMask() }
                        .labelStyle(.iconOnly)
                        .buttonStyle(ChipStyle(isSelected: false))
                        .disabled(model.settings.masks.count >= EditSettings.maximumMasks)
                }
                .padding(.horizontal)
            }
            if let index = model.selectedMaskIndex {
                Menu("Mask options", systemImage: "ellipsis.circle") {
                    Button(model.settings.masks[index].isVisible ? "Hide effect" : "Show effect", systemImage: "eye") {
                        change { $0.isVisible.toggle() }
                    }
                    Button(model.settings.masks[index].isInverted ? "Undo invert" : "Invert",
                           systemImage: "circle.lefthalf.filled.inverse") { change { $0.isInverted.toggle() } }
                    Button("Erase all strokes", systemImage: "eraser") { change { $0.strokes = [] } }
                    Button("Delete mask", systemImage: "trash", role: .destructive) { model.deleteSelectedMask() }
                }
                .labelStyle(.iconOnly)
                .font(.title3)
                .frame(width: 48, height: 44)
            }
        }
        .frame(height: 44)
    }

    private func change(_ edit: (inout Mask) -> Void) {
        guard let index = model.selectedMaskIndex else { return }
        edit(&model.settings.masks[index])
        model.commit()
    }

    @ViewBuilder private var brush: some View {
        HStack(spacing: 8) {
            Button("Paint") { paint(erases: false) }
                .buttonStyle(ChipStyle(isSelected: !model.changesLastStroke && !model.brush.erases))
            Button("Erase") { paint(erases: true) }
                .buttonStyle(ChipStyle(isSelected: !model.changesLastStroke && model.brush.erases))
            Button("Last stroke") { model.changesLastStroke = true }
                .buttonStyle(ChipStyle(isSelected: model.changesLastStroke))
                .disabled(!model.hasStroke)
                .opacity(model.hasStroke ? 1 : 0.5)
                .accessibilityHint("The sliders change the stroke that you painted last.")
            Spacer()
            Button(model.showsOverlay ? "Hide red" : "Show red") { model.showsOverlay.toggle() }
                .font(.subheadline)
        }
        .lineLimit(1)
        .frame(height: 44)
        slider("Size", $model.shownBrush.size, 4...150, neutral: 30)
        slider("Feather", $model.shownBrush.feather, 0...100, neutral: 70)
        slider("Flow", $model.shownBrush.flow, 2...100, neutral: 100)
        slider("Opacity", $model.shownBrush.opacity, 5...100, neutral: 100)
    }

    private func paint(erases: Bool) {
        model.changesLastStroke = false
        model.brush.erases = erases
    }

    private func slider(_ title: String, _ value: Binding<Double>, _ range: ClosedRange<Double>, neutral: Double) -> some View {
        ValueSlider(title: title, value: value, range: range, neutral: neutral,
                    onEditing: { model.showsBrush = $0 && !model.changesLastStroke }, onCommit: model.commit)
    }
}

/// The brush at its real size and softness, in the middle of the photo.
struct BrushPreview: View {
    let brush: BrushSettings

    var body: some View {
        let core = min(1 - brush.feather / 100, 0.98), flow = brush.flow / 100
        // The middle of a straight stroke gets two radii of flow.
        let strength = (1 - (1 - flow) * (1 - flow)) * brush.opacity / 100
        let stops = (0...12).map { step in
            let t = Double(step) / 12
            return Gradient.Stop(color: (brush.erases ? Color.white : .red).opacity(0.8 * strength * (1 - t * t * (3 - 2 * t))),
                                 location: core + (1 - core) * t)
        }
        Circle()
            .fill(RadialGradient(stops: stops, center: .center, startRadius: 0, endRadius: brush.size))
            .overlay { Circle().stroke(.black.opacity(0.6), lineWidth: 3) }
            .overlay { Circle().stroke(.white, lineWidth: 1) }
            .frame(width: brush.size * 2, height: brush.size * 2)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}
