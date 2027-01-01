import Exporting
import SwiftUI
import UniformTypeIdentifiers

struct ExportSheet: View {
    @Bindable var model: EditorModel
    @Environment(\.dismiss) private var dismiss
    @State private var isChoosing = false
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
                }
                Section {
                    Button("Save to Photos", systemImage: "photo") {
                        Task { isSaved = await model.exportToPhotos() }
                    }
                    if let folder = model.exportFolder.url, model.exportFolder.isReachable {
                        Button("Save to “\(folder.lastPathComponent)”", systemImage: "folder") {
                            if model.exportFolder.isReachable { saveToFolder() } else { isChoosing = true }
                        }
                        Button("Save to another folder", systemImage: "folder.badge.plus") { isChoosing = true }
                    } else {
                        Button("Save to Files", systemImage: "folder") { isChoosing = true }
                    }
                }
            }
            .disabled(model.isBusy)
            .safeAreaInset(edge: .bottom) { problem }
            .navigationTitle("Export")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                // In the title, because an iPhone SE has no room below the buttons.
                ToolbarItem(placement: .principal) { status }
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        // Half of an iPhone SE would hide the buttons.
        .presentationDetents([.fraction(0.88), .large])
        .interactiveDismissDisabled(model.isBusy)
        .onChange(of: model.exportOptions) { isSaved = false }
        .onDisappear { model.errorMessage = nil }
        .fileImporter(isPresented: $isChoosing, allowedContentTypes: [.folder]) { result in
            switch result {
            case .success(let folder) where folder.pathComponents.contains(".Trash"):
                model.errorMessage = "“\(folder.lastPathComponent)” is in Recently Deleted. Choose another folder."
            case .success(let folder):
                model.exportFolder.choose(folder)
                saveToFolder()
            case .failure(let error): model.errorMessage = error.localizedDescription
            }
        }
        .fileDialogDefaultDirectory(model.exportFolder.isReachable ? model.exportFolder.url : nil)
    }

    private func saveToFolder() {
        isSaved = false
        model.errorMessage = nil
        Task { isSaved = await model.exportToFolder() }
    }

    @ViewBuilder private var status: some View {
        if model.isBusy {
            HStack {
                ProgressView()
                Text("Developing the photo")
            }
            .font(.subheadline)
        } else if isSaved {
            Label("Saved", systemImage: "checkmark.circle.fill").labelStyle(.titleAndIcon).foregroundStyle(.green)
        } else {
            Text("Export").font(.headline)
        }
    }

    @ViewBuilder private var problem: some View {
        if let error = model.errorMessage {
            Text(error)
                .font(.subheadline)
                .foregroundStyle(.red)
                .frame(maxWidth: .infinity)
                .padding()
                .background(.bar)
        }
    }
}
