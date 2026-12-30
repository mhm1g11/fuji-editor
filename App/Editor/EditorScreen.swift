import RawDecoding
import SwiftUI
import UniformTypeIdentifiers

struct EditorScreen: View {
    @State private var model = EditorModel()
    @State private var isImporting = false

    private var rawTypes: [UTType] {
        [UTType("com.fuji.raw-image"), UTType(filenameExtension: "raf"), .rawImage].compactMap { $0 }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                photo
                if model.preview != nil { controls }
                Text(model.status)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .padding(.bottom, 8)
            .background(.black)
            .navigationTitle(model.fileName ?? "Fuji Editor")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Open", systemImage: "folder") { isImporting = true }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Export", systemImage: "square.and.arrow.down") { Task { await model.export() } }
                        .disabled(model.preview == nil)
                }
            }
            .disabled(model.isBusy)
        }
        .fileImporter(isPresented: $isImporting, allowedContentTypes: rawTypes) { result in
            switch result {
            case .success(let url): Task { await model.open(url) }
            case .failure(let error): model.errorMessage = error.localizedDescription
            }
        }
        .alert("Something went wrong", isPresented: Binding(
            get: { model.errorMessage != nil }, set: { if !$0 { model.errorMessage = nil } })
        ) {} message: { Text(model.errorMessage ?? "") }
    }

    @ViewBuilder private var photo: some View {
        ZStack {
            if let image = model.preview, let renderer = model.renderer {
                PhotoView(renderer: renderer, source: image.texture, settings: model.settings)
                    .aspectRatio(CGFloat(image.texture.width) / CGFloat(image.texture.height), contentMode: .fit)
            } else if !model.isBusy {
                ContentUnavailableView("No photo open", systemImage: "camera.aperture",
                                       description: Text("Open a RAF file from the Files app."))
            }
            if model.isBusy { ProgressView().controlSize(.large) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var controls: some View {
        VStack(spacing: 10) {
            Picker("Decoder", selection: $model.decoderKind) {
                ForEach(DecoderKind.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .onChange(of: model.decoderKind) { Task { await model.develop() } }
            AdjustmentSlider(title: "Exposure", value: $model.settings.exposure, range: -5...5, format: "%+.2f")
            AdjustmentSlider(title: "Temperature", value: $model.settings.temperature, range: -100...100, format: "%+.0f")
            AdjustmentSlider(title: "Tint", value: $model.settings.tint, range: -100...100, format: "%+.0f")
        }
        .padding(.horizontal)
    }
}

/// Tap the value to reset it.
struct AdjustmentSlider: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let format: String

    var body: some View {
        HStack {
            Text(title).frame(width: 96, alignment: .leading)
            Slider(value: $value, in: range).accessibilityLabel(title)
            Button(String(format: format, value)) { value = 0 }
                .monospacedDigit()
                .frame(width: 56, alignment: .trailing)
                .accessibilityLabel("Reset \(title)")
        }
        .font(.subheadline)
        .tint(.white)
    }
}
