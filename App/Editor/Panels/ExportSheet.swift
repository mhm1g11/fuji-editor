import Exporting
import SwiftUI

struct ExportSheet: View {
    @Bindable var model: EditorModel
    @Environment(\.dismiss) private var dismiss
    @State private var file: URL?
    @State private var isMoving = false
    @State private var isSaved = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Size", selection: $model.exportOptions.size) {
                        ForEach(ExportSize.allCases) { Text($0.title).tag($0) }
                    }
                    if let size = model.exportSize {
                        LabeledContent("Result", value: "\(size.width) × \(size.height)")
                    }
                    LabeledContent("Quality") {
                        Slider(value: $model.exportOptions.quality, in: 0.5...1)
                        Text("\(Int((model.exportOptions.quality * 100).rounded()))").monospacedDigit().frame(width: 36)
                    }
                    Toggle("Keep location", isOn: $model.exportOptions.keepsLocation).tint(.green)
                } footer: {
                    Text("2048 px is the long edge. A square gives 2048 × 2048.")
                }
                Section {
                    Button("Save to Photos", systemImage: "photo") {
                        Task { isSaved = await model.exportToPhotos() }
                    }
                    Button("Save to Files", systemImage: "folder") {
                        Task {
                            file = await model.makeJPEG()
                            isMoving = file != nil
                        }
                    }
                }
            }
            .disabled(model.isBusy)
            // Outside the form, because the half-height sheet would hide its last rows.
            .safeAreaInset(edge: .bottom) { status }
            .navigationTitle("Export")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        // Half of an iPhone SE would hide the buttons.
        .presentationDetents([.fraction(0.8), .large])
        .interactiveDismissDisabled(model.isBusy)
        .onChange(of: model.exportOptions) { isSaved = false }
        .onDisappear { model.errorMessage = nil }
        .fileMover(isPresented: $isMoving, file: file) { result in
            switch result {
            case .success: isSaved = true
            case .failure(let error): model.errorMessage = error.localizedDescription
            }
        }
    }

    @ViewBuilder private var status: some View {
        if model.isBusy || isSaved || model.errorMessage != nil {
            VStack(spacing: 6) {
                if model.isBusy {
                    HStack {
                        ProgressView()
                        Text("Developing the full photo").foregroundStyle(.secondary)
                    }
                } else if isSaved {
                    Label("Saved", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                }
                if let error = model.errorMessage { Text(error).foregroundStyle(.red) }
            }
            .font(.subheadline)
            .frame(maxWidth: .infinity)
            .padding()
            .background(.bar)
        }
    }
}
