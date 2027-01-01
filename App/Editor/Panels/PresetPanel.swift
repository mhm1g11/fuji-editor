import EditModel
import Presets
import RenderEngine
import SwiftUI
import UniformTypeIdentifiers

/// The presets on the phone and the folder that they are shared with.
@MainActor @Observable
final class PresetLibrary {
    private(set) var presets: [Preset] = []
    private(set) var folderName: String?
    var message: String?

    private let store: PresetStore?
    /// Only this queue uses the store. A file in iCloud Drive can take a while, and the editor must not wait for it.
    private let queue = DispatchQueue(label: "presets", qos: .userInitiated)
    private static let bookmarkKey = "presetFolder"

    init() {
        store = try? PresetStore(folder: URL.documentsDirectory.appending(path: "Presets", directoryHint: .isDirectory))
        if store == nil { message = "The presets folder could not be opened." }
        presets = store?.presets ?? []
        sync()
    }

    var categories: [String] {
        var seen = Set<String>()
        return presets.map(\.category).filter { seen.insert($0).inserted }
    }

    /// Runs `work`, then syncs the shared folder. `work` returns what the user should know.
    private func perform(_ work: @escaping (PresetStore) throws -> String?) {
        guard let store else { return }
        let shared = folder()
        queue.async {
            var notes: [String] = []
            do { if let note = try work(store) { notes.append(note) } } catch { notes.append(error.localizedDescription) }
            if let shared {
                let scoped = shared.startAccessingSecurityScopedResource()
                do { try store.sync(with: shared) } catch { notes.append(error.localizedDescription) }
                if scoped { shared.stopAccessingSecurityScopedResource() }
            }
            notes += store.problems
            let presets = store.presets, message = notes.joined(separator: "\n\n")
            DispatchQueue.main.async {
                self.presets = presets
                if !message.isEmpty { self.message = message }
            }
        }
    }

    func sync() { perform { _ in nil } }

    func save(_ preset: Preset) {
        perform { store in
            try store.save(preset)
            return nil
        }
    }

    func delete(_ preset: Preset) {
        perform { store in
            try store.delete(preset.id)
            return nil
        }
    }

    func duplicate(_ preset: Preset) {
        var copy = preset
        copy.id = UUID()
        copy.name += " copy"
        save(copy)
    }

    func importFiles(_ urls: [URL]) {
        perform { store in
            var report: [String] = []
            for url in urls {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                do {
                    let data = try Data(contentsOf: url)
                    let kind = url.pathExtension.lowercased()
                    if kind == "json" {
                        try store.save(Preset.read(data))
                    } else if kind == "lcpreset" {
                        let result = try LightCraftImporter.read(data, fileName: url.lastPathComponent)
                        for preset in result.presets { try store.save(preset) }
                        report.append("\(result.presets.count) presets were imported.")
                        if !result.skipped.isEmpty {
                            report.append("Some of them have settings that this app does not have:\n" + result.skipped.map {
                                $0.presets.count == 1 ? "\($0.setting) in \($0.presets[0])" : "\($0.setting) in \($0.presets.count) presets"
                            }.joined(separator: "\n"))
                        }
                    } else {
                        let result = try LightroomImporter.read(data, fileName: url.lastPathComponent)
                        try store.save(result.preset)
                        if !result.skipped.isEmpty {
                            report.append("\(result.preset.name) was imported without:\n" + result.skipped.joined(separator: "\n"))
                        }
                    }
                } catch is DecodingError {
                    report.append("\(url.lastPathComponent) is not a valid preset.")
                } catch {
                    report.append(error.localizedDescription)
                }
            }
            return report.isEmpty ? nil : report.joined(separator: "\n\n")
        }
    }

    // MARK: Shared folder

    private func folder() -> URL? {
        guard let bookmark = UserDefaults.standard.data(forKey: Self.bookmarkKey) else { return nil }
        var isStale = false
        guard let url = try? URL(resolvingBookmarkData: bookmark, bookmarkDataIsStale: &isStale) else {
            message = "The preset folder cannot be found. Choose it again."
            return nil
        }
        if isStale { remember(url) }
        folderName = url.lastPathComponent
        return url
    }

    private func remember(_ url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            UserDefaults.standard.set(try url.bookmarkData(), forKey: Self.bookmarkKey)
        } catch {
            message = error.localizedDescription
        }
    }

    func choose(_ url: URL) {
        remember(url)
        sync()
    }

    func forgetFolder() {
        UserDefaults.standard.removeObject(forKey: Self.bookmarkKey)
        folderName = nil
    }
}

/// Small pictures of the open photo with each preset. Only presets on screen get one, and it is kept until the photo changes.
@MainActor @Observable
final class PresetThumbnails {
    /// Everything but the preset that changes a picture.
    struct Base: Equatable {
        var photo: UUID?
        var geometry: Geometry
        /// Presets leave these as they are.
        var perPhoto: [Double]
    }

    private var pictures: [UUID: (preset: Preset, image: CGImage)] = [:]
    @ObservationIgnored private var base: Base?
    @ObservationIgnored private var photo: (source: UUID, small: PreparedImage)?
    /// Presets on screen without a picture, the newest last.
    @ObservationIgnored private var waiting: [Preset] = []
    @ObservationIgnored private var isDrawing = false
    /// Presets whose picture belongs to `base`.
    @ObservationIgnored private var fresh: Set<UUID> = []

    /// While a new picture is drawn, the old one stays.
    func picture(_ preset: Preset) -> CGImage? { pictures[preset.id]?.image }

    static func base(_ model: EditorModel) -> Base {
        var geometry = model.settings.geometry
        if geometry.aspect == .whiteSquare { geometry.aspect = .free }
        return Base(photo: model.image?.id, geometry: geometry,
                    perPhoto: Preset.perPhoto.map { model.settings.values[$0] })
    }

    func want(_ preset: Preset, model: EditorModel) {
        let now = Self.base(model)
        if now != base {
            if now.photo != base?.photo { pictures = [:] }
            base = now
            fresh = []
        }
        if fresh.contains(preset.id), pictures[preset.id]?.preset == preset { return }
        waiting.removeAll { $0.id == preset.id }
        waiting.append(preset)
        if !isDrawing { Task { await draw(model) } }
    }

    func forget(_ preset: Preset) { waiting.removeAll { $0.id == preset.id } }

    private func draw(_ model: EditorModel) async {
        guard !isDrawing else { return }
        isDrawing = true
        defer { isDrawing = false }
        while !waiting.isEmpty {
            let preset = waiting.removeFirst()
            guard let base, let image = model.image, let renderer = model.renderer, image.id == base.photo else { continue }
            if photo?.source != base.photo {
                guard let small = await Task.detached(operation: { try? image.reduced() }).value else { return }
                photo = (image.id, small)
            }
            guard let small = photo?.small else { return }
            var settings = preset.applied(to: model.settings)
            settings.geometry = base.geometry
            settings.masks = []
            // Too fine to see at this size, and slow to draw.
            settings.values[.grain] = 0
            let cropped = base.geometry.croppedSize(width: model.imageSize.width, height: model.imageSize.height)
            let scale = 300 / min(cropped.width, cropped.height)
            let size = (width: max(1, Int(cropped.width * scale)), height: max(1, Int(cropped.height * scale)))
            let result = await Task.detached(priority: .utility) { [settings] in
                try? renderer.renderImage(small, settings: settings, space: .sRGB, size: size)
            }.value
            // The crop or the photo can change while this is drawn.
            if let result, base == self.base {
                pictures[preset.id] = (preset, result)
                fresh.insert(preset.id)
            }
        }
    }
}

struct PresetPanel: View {
    @Bindable var model: EditorModel
    @Bindable var library: PresetLibrary
    let thumbnails: PresetThumbnails
    @State private var filter = Self.all
    @State private var editing: Draft?
    @State private var isPicking = false
    @State private var picksFolder = false

    private static let all = "All", favorites = "Favourites"

    struct Draft: Identifiable {
        let id = UUID()
        /// Nil makes a new preset from the edit.
        var preset: Preset?
        var name: String
        var category: String
        var includesPerPhoto = false
    }

    private struct ThumbnailKey: Equatable {
        var base: PresetThumbnails.Base
        var preset: Preset
    }

    private var shown: [Preset] {
        switch filter {
        case Self.all: library.presets
        case Self.favorites: library.presets.filter(\.isFavorite)
        default: library.presets.filter { $0.category == filter }
        }
    }

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 0) {
                ChipRow(choices: [Self.all, Self.favorites] + library.categories, selection: $filter) { $0 }
                Menu("Preset options", systemImage: "ellipsis.circle") {
                    Button("Save this edit as a preset", systemImage: "plus") { newPreset() }
                    Button("Import presets", systemImage: "square.and.arrow.down") { pick(folder: false) }
                    Section(library.folderName.map { "Shared folder: \($0)" } ?? "Shared folder") {
                        if library.folderName != nil {
                            Button("Sync now", systemImage: "arrow.triangle.2.circlepath") { library.sync() }
                            Button("Stop sharing", systemImage: "xmark") { library.forgetFolder() }
                        }
                        Button("Choose folder in iCloud Drive", systemImage: "icloud") { pick(folder: true) }
                    }
                }
                .labelStyle(.iconOnly)
                .font(.title3)
                .frame(width: 48, height: 44)
            }
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 10) {
                    Button { newPreset() } label: {
                        card(name: "Save edit") {
                            Image(systemName: "plus").font(.title2).frame(maxWidth: .infinity, maxHeight: .infinity)
                                .background(Color(white: 0.17))
                        }
                    }
                    ForEach(shown) { preset in
                        Button {
                            model.settings = preset.applied(to: model.settings)
                            model.commit()
                        } label: { card(name: preset.name, isFavorite: preset.isFavorite) { thumbnail(preset) } }
                        .contextMenu { actions(preset) }
                    }
                }
                .buttonStyle(.plain)
                .padding(.horizontal)
            }
            Spacer(minLength: 0)
        }
        .onChange(of: library.presets) {
            if ![Self.all, Self.favorites].contains(filter), !library.categories.contains(filter) { filter = Self.all }
        }
        .sheet(item: $editing) { PresetForm(draft: $0, categories: library.categories, onSave: finish) }
        .fileImporter(isPresented: $isPicking,
                      allowedContentTypes: picksFolder ? [.folder]
                          : [.json, .xml, UTType(filenameExtension: "xmp"), UTType(filenameExtension: "lcpreset")].compactMap { $0 },
                      allowsMultipleSelection: !picksFolder) { result in
            switch result {
            case .success(let urls):
                if picksFolder { urls.first.map(library.choose) } else { library.importFiles(urls) }
            case .failure(let error): library.message = error.localizedDescription
            }
        }
        .alert("Presets", isPresented: Binding(get: { library.message != nil }, set: { if !$0 { library.message = nil } })) {
        } message: { Text(library.message ?? "") }
    }

    private func card(name: String, isFavorite: Bool = false, @ViewBuilder picture: () -> some View) -> some View {
        VStack(spacing: 6) {
            picture()
                .frame(width: 96, height: 120)
                .clipShape(.rect(cornerRadius: 8))
                // Clipping hides the rest of a wide photo, but it would still take the taps of the next card.
                .allowsHitTesting(false)
                .overlay(alignment: .topTrailing) {
                    if isFavorite { Image(systemName: "star.fill").font(.caption2).padding(6).shadow(radius: 2) }
                }
            Text(name).font(.caption).lineLimit(1).frame(width: 96)
        }
        .contentShape(.rect)
    }

    private func thumbnail(_ preset: Preset) -> some View {
        Group {
            if let image = thumbnails.picture(preset) {
                Image(decorative: image, scale: 1).resizable().scaledToFill()
            } else {
                Color(white: 0.12)
            }
        }
        .onChange(of: ThumbnailKey(base: PresetThumbnails.base(model), preset: preset), initial: true) {
            thumbnails.want(preset, model: model)
        }
        .onAppear { thumbnails.want(preset, model: model) }
        .onDisappear { thumbnails.forget(preset) }
    }

    @ViewBuilder private func actions(_ preset: Preset) -> some View {
        Button(preset.isFavorite ? "Remove from favourites" : "Add to favourites", systemImage: "star") {
            var changed = preset
            changed.isFavorite.toggle()
            library.save(changed)
        }
        Button("Rename or move", systemImage: "pencil") {
            editing = Draft(preset: preset, name: preset.name, category: preset.category)
        }
        Button("Duplicate", systemImage: "plus.square.on.square") { library.duplicate(preset) }
        Button("Replace with this edit", systemImage: "arrow.triangle.2.circlepath") {
            var changed = Preset(name: preset.name, category: preset.category, from: model.settings,
                                 includesPerPhoto: Preset.perPhoto.contains { preset.values.stored[$0] != nil })
            changed.id = preset.id
            changed.isFavorite = preset.isFavorite
            library.save(changed)
        }
        Button("Delete", systemImage: "trash", role: .destructive) { library.delete(preset) }
    }

    private func pick(folder: Bool) {
        picksFolder = folder
        isPicking = true
    }

    private func newPreset() {
        let category = [Self.all, Self.favorites].contains(filter) ? Preset.defaultCategory : filter
        editing = Draft(name: "", category: category)
    }

    private func finish(_ draft: Draft) {
        if var preset = draft.preset {
            preset.name = draft.name
            preset.category = draft.category
            library.save(preset)
        } else {
            library.save(Preset(name: draft.name, category: draft.category, from: model.settings,
                                includesPerPhoto: draft.includesPerPhoto))
        }
    }
}

private struct PresetForm: View {
    @State var draft: PresetPanel.Draft
    let categories: [String]
    let onSave: (PresetPanel.Draft) -> Void
    @Environment(\.dismiss) private var dismiss

    private var name: String { draft.name.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationStack {
            Form {
                TextField("Name", text: $draft.name)
                TextField("Category", text: $draft.category)
                if !categories.isEmpty {
                    Menu("Choose a category") {
                        ForEach(categories, id: \.self) { category in Button(category) { draft.category = category } }
                    }
                }
                if draft.preset == nil {
                    Toggle("Include exposure and white balance", isOn: $draft.includesPerPhoto).tint(.green)
                }
            }
            .navigationTitle(draft.preset == nil ? "New preset" : "Preset")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        draft.name = name
                        if draft.category.trimmingCharacters(in: .whitespaces).isEmpty { draft.category = Preset.defaultCategory }
                        onSave(draft)
                        dismiss()
                    }
                    .disabled(name.isEmpty)
                }
            }
        }
        .presentationDetents([.medium])
    }
}
