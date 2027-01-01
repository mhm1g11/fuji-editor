import EditModel
import SwiftUI

struct MaskPanel: View {
    @Bindable var model: EditorModel

    var body: some View {
        VStack(spacing: 4) {
            masks
            if let index = model.selectedMaskIndex {
                Picker("Mode", selection: $model.isPainting) {
                    Text("Brush").tag(true)
                    Text("Adjust").tag(false)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)
                ScrollView {
                    VStack(spacing: 2) {
                        if model.isPainting { brush(index) } else {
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

    @ViewBuilder private func brush(_ index: Int) -> some View {
        HStack(spacing: 8) {
            Button("Paint", systemImage: "paintbrush.pointed") { model.brush.erases = false }
                .buttonStyle(ChipStyle(isSelected: !model.brush.erases))
            Button("Erase", systemImage: "eraser") { model.brush.erases = true }
                .buttonStyle(ChipStyle(isSelected: model.brush.erases))
            Spacer()
            Button(model.showsOverlay ? "Hide red" : "Show red") { model.showsOverlay.toggle() }
                .font(.subheadline)
        }
        .frame(height: 44)
        ValueSlider(title: "Size", value: $model.brush.size, range: 4...150, neutral: 30)
        ValueSlider(title: "Feather", value: $model.brush.feather, range: 0...100, neutral: 70)
        ValueSlider(title: "Flow", value: $model.brush.flow, range: 2...100, neutral: 60)
        ValueSlider(title: "Opacity", value: $model.brush.opacity, range: 5...100, neutral: 100)
    }
}
