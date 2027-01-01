import EditModel
import RawDecoding
import SwiftUI
import UniformTypeIdentifiers

struct EditorScreen: View {
    @State private var model = EditorModel()
    @State private var library = PresetLibrary()
    @State private var thumbnails = PresetThumbnails()
    @State private var isImporting = false
    @State private var importFolder = ImportFolder.url
    @State private var isExporting = false

    private var rawTypes: [UTType] {
        [UTType("com.fuji.raw-image"), UTType(filenameExtension: "raf"), .rawImage].compactMap { $0 }
    }

    var body: some View {
        NavigationStack {
            GeometryReader { space in
                VStack(spacing: 0) {
                    PhotoArea(model: model, isImporting: $isImporting)
                    if model.image != nil {
                        // An iPhone SE needs the room for the photo.
                        panel
                            .frame(height: space.size.height < 640 ? 200 : 236)
                            .frame(maxWidth: .infinity)
                        toolBar
                    }
                }
            }
            .ignoresSafeArea(.keyboard)
            .background(.black)
            .navigationTitle(model.fileName ?? "Fuji Editor")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { toolbar }
            .disabled(model.isBusy)
        }
        .tint(.white)
        .background {
            // On its own, so that the picker for presets does not start in the folder of the photos.
            Color.clear
                .fileImporter(isPresented: $isImporting, allowedContentTypes: rawTypes) { result in
                    switch result {
                    case .success(let url):
                        ImportFolder.remember(folderOf: url)
                        importFolder = ImportFolder.url
                        Task { await model.open(url) }
                    case .failure(let error): model.errorMessage = error.localizedDescription
                    }
                }
                .fileDialogDefaultDirectory(importFolder)
        }
        .sheet(isPresented: $isExporting) { ExportSheet(model: model) }
        .alert("Something went wrong", isPresented: Binding(
            get: { model.errorMessage != nil && !isExporting }, set: { if !$0 { model.errorMessage = nil } })
        ) {} message: { Text(model.errorMessage ?? "") }
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Menu("Photos", systemImage: "folder") {
                Button("Open from Files", systemImage: "folder") { isImporting = true }
                if !model.recent.isEmpty {
                    Section("Recent") { RecentButtons(model: model, count: 8) }
                }
                if model.image != nil {
                    Section(model.status) {
                        Picker("RAW decoder", selection: Binding(
                            get: { model.decoderKind }, set: { kind in Task { await model.changeDecoder(kind) } })) {
                            ForEach(DecoderKind.allCases) { Text($0.title).tag($0) }
                        }
                        .pickerStyle(.menu)
                    }
                    Button("Reset all edits", systemImage: "arrow.counterclockwise", role: .destructive) { model.reset() }
                }
            }
        }
        if model.image != nil {
            ToolbarItemGroup(placement: .topBarTrailing) {
                UndoButton(model: model)
                RedoButton(model: model)
                Button("Export", systemImage: "square.and.arrow.up") { isExporting = true }
            }
        }
    }

    @ViewBuilder private var panel: some View {
        switch model.tool {
        case .presets: PresetPanel(model: model, library: library, thumbnails: thumbnails)
        case .adjust: AdjustPanel(model: model)
        case .crop: CropPanel(model: model)
        case .masks: MaskPanel(model: model)
        }
    }

    private var toolBar: some View {
        HStack {
            ForEach(Tool.allCases) { tool in
                Button { model.tool = tool } label: {
                    VStack(spacing: 3) {
                        Image(systemName: tool.symbol).font(.title3)
                        Text(tool.title).font(.caption2)
                    }
                    .frame(maxWidth: .infinity, minHeight: 48)
                    .contentShape(.rect)
                }
                .foregroundStyle(model.tool == tool ? .white : .secondary)
                .accessibilityAddTraits(model.tool == tool ? .isSelected : [])
            }
        }
        .buttonStyle(.plain)
        .padding(.top, 4)
    }
}

// These are views of their own, because a moving slider draws every view again that reads the edit.

/// The photo, or what to do without one.
private struct PhotoArea: View {
    let model: EditorModel
    @Binding var isImporting: Bool

    var body: some View {
        ZStack {
            if let image = model.image, let renderer = model.renderer {
                PhotoView(model: model, renderer: renderer, image: image, settings: model.settings, tool: model.tool,
                          isPainting: model.isPainting, overlay: overlay)
                if model.tool == .crop, model.settings.geometry.aspect != .whiteSquare { CropOverlay(model: model) }
                if model.tool == .masks, model.showsBrush {
                    // In an overlay, so that a big brush does not change the layout.
                    Color.clear.overlay { BrushPreview(brush: model.brush) }.allowsHitTesting(false)
                }
            } else if !model.isBusy {
                ContentUnavailableView {
                    Label("No photo open", systemImage: "camera.aperture")
                } description: {
                    Text("Open a RAF file from the Files app.")
                } actions: {
                    Button("Open from Files") { isImporting = true }.buttonStyle(.bordered)
                    RecentButtons(model: model, count: 5)
                }
            }
            if model.isBusy { ProgressView().controlSize(.large) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
    }

    /// The red mask shows while painting, and hides while its adjustments are set.
    private var overlay: Int? {
        model.tool == .masks && model.isPainting && model.showsOverlay ? model.selectedMaskIndex : nil
    }
}

private struct RecentButtons: View {
    let model: EditorModel
    let count: Int

    var body: some View {
        ForEach(model.recent.prefix(count), id: \.self) { url in
            Button(url.deletingPathExtension().lastPathComponent) { Task { await model.openCopy(url) } }
        }
    }
}

private struct UndoButton: View {
    let model: EditorModel
    var body: some View {
        Button("Undo", systemImage: "arrow.uturn.backward") { model.undo() }.disabled(!model.canUndo)
    }
}

private struct RedoButton: View {
    let model: EditorModel
    var body: some View {
        Button("Redo", systemImage: "arrow.uturn.forward") { model.redo() }.disabled(!model.canRedo)
    }
}
