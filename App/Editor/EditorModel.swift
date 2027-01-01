import CoreGraphics
import EditModel
import Exporting
import Foundation
import Observation
import os
import Photos
import RawDecoding
import RenderEngine

enum Tool: String, CaseIterable, Identifiable {
    case presets, adjust, crop, masks
    var id: String { rawValue }
    var title: String { rawValue.capitalized }
    var symbol: String {
        switch self {
        case .presets: "camera.filters"
        case .adjust: "slider.horizontal.3"
        case .crop: "crop.rotate"
        case .masks: "paintbrush.pointed"
        }
    }
}

/// How the brush paints.
struct BrushSettings: Equatable {
    /// Radius in points on screen, so a zoomed photo gets a finer brush.
    var size: Double = 30
    var feather: Double = 70
    var flow: Double = 100
    var opacity: Double = 100
    var erases = false
}

@MainActor @Observable
final class EditorModel {
    /// The live edit. Call `commit` when a change is complete, so that it can be undone.
    var settings = EditSettings()
    var tool = Tool.adjust {
        didSet { if tool != oldValue { commit() } }
    }
    var decoderKind = DecoderKind.apple
    private(set) var image: PreparedImage?
    private(set) var fileName: String?
    private(set) var status = ""
    private(set) var isBusy = false
    private(set) var recent: [URL] = []
    var errorMessage: String?

    /// The brush that the next stroke uses.
    var brush = BrushSettings()
    /// The brush sliders change the last stroke instead of the next one.
    var changesLastStroke = false
    /// A brush slider moves, so the photo shows the brush.
    var showsBrush = false
    /// Long edge of the whole photo in points on screen, with zoom.
    @ObservationIgnored var longEdgeOnScreen = 1.0
    var selectedMask: UUID? {
        didSet { if selectedMask != oldValue { changesLastStroke = false } }
    }
    var isPainting = true
    var showsOverlay = true

    var exportOptions = EditorModel.savedExportOptions {
        didSet { UserDefaults.standard.set(try? JSONEncoder().encode(exportOptions), forKey: "exportOptions") }
    }

    let exportFolder = ExportFolder()
    let renderer: Renderer?
    private var rawURL: URL?
    private var committed = EditSettings()
    private var undoStack: [EditSettings] = []
    private var redoStack: [EditSettings] = []

    init() {
        renderer = try? Renderer()
        if renderer == nil { errorMessage = "This device cannot run the editor's GPU code." }
        listRecent()
    }

    private static var savedExportOptions: ExportOptions {
        UserDefaults.standard.data(forKey: "exportOptions")
            .flatMap { try? JSONDecoder().decode(ExportOptions.self, from: $0) } ?? ExportOptions()
    }

    // MARK: Undo

    var canUndo: Bool { !undoStack.isEmpty || settings != committed }
    var canRedo: Bool { !redoStack.isEmpty && settings == committed }

    func commit() {
        guard settings != committed else { return }
        undoStack.append(committed)
        if undoStack.count > 200 { undoStack.removeFirst() }
        redoStack = []
        committed = settings
        save()
    }

    func undo() {
        commit()
        guard let previous = undoStack.popLast() else { return }
        redoStack.append(settings)
        restore(previous)
    }

    func redo() {
        guard canRedo, let next = redoStack.popLast() else { return }
        undoStack.append(settings)
        restore(next)
    }

    private func restore(_ state: EditSettings) {
        settings = state
        committed = state
        if !state.masks.contains(where: { $0.id == selectedMask }) { selectedMask = state.masks.last?.id }
        save()
    }

    func reset() {
        settings = EditSettings()
        selectedMask = nil
        commit()
    }

    // MARK: Files

    private static let originals = URL.documentsDirectory.appending(path: "Originals", directoryHint: .isDirectory)
    private static let edits = URL.documentsDirectory.appending(path: "Edits", directoryHint: .isDirectory)

    private static func editURL(for raw: URL) -> URL {
        edits.appending(path: raw.lastPathComponent).appendingPathExtension("json")
    }

    /// Writes the edit next to the copied RAF after every change, so the app can close at any time.
    private func save() {
        guard let rawURL else { return }
        do {
            try FileManager.default.createDirectory(at: Self.edits, withIntermediateDirectories: true)
            let saved = SavedEdit(settings: committed, decoder: decoderKind)
            try JSONEncoder().encode(saved).write(to: Self.editURL(for: rawURL), options: .atomic)
        } catch {
            errorMessage = "The edit could not be saved. \(error.localizedDescription)"
        }
    }

    private func listRecent() {
        let keys: [URLResourceKey] = [.addedToDirectoryDateKey]
        let files = (try? FileManager.default.contentsOfDirectory(at: Self.originals, includingPropertiesForKeys: keys)) ?? []
        func added(_ url: URL) -> Date { (try? url.resourceValues(forKeys: Set(keys)))?.addedToDirectoryDate ?? .distantPast }
        recent = files.filter { $0.pathExtension.lowercased() == "raf" }.sorted { added($0) > added($1) }
    }

    /// Copies the RAF into the app, so that the original stays where it is, untouched.
    func open(_ picked: URL) async {
        guard !isBusy else { return }
        let scoped = picked.startAccessingSecurityScopedResource()
        defer { if scoped { picked.stopAccessingSecurityScopedResource() } }
        do {
            let folder = Self.originals
            let copy = try await Task.detached { () throws -> URL in
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let target = folder.appending(path: picked.lastPathComponent)
                // Camera file names repeat, so an existing file with other content gets a new name.
                if FileManager.default.fileExists(atPath: target.path) {
                    if FileManager.default.contentsEqual(atPath: target.path, andPath: picked.path) { return target }
                    let name = "\(picked.deletingPathExtension().lastPathComponent)-\(UUID().uuidString.prefix(6))"
                    let other = folder.appending(path: name).appendingPathExtension(picked.pathExtension)
                    try FileManager.default.copyItem(at: picked, to: other)
                    return other
                }
                try FileManager.default.copyItem(at: picked, to: target)
                return target
            }.value
            listRecent()
            await openCopy(copy)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Opens a photo that is already in the app, with its saved edit.
    func openCopy(_ copy: URL) async {
        guard !isBusy else { return }
        commit()
        rawURL = nil
        image = nil
        fileName = copy.deletingPathExtension().lastPathComponent
        var loaded = EditSettings()
        let edit = Self.editURL(for: copy)
        if let data = try? Data(contentsOf: edit) {
            if let saved = try? JSONDecoder().decode(SavedEdit.self, from: data) {
                loaded = saved.settings
                decoderKind = saved.decoder
            } else {
                // Keep the damaged file, because the next change writes a new one.
                let aside = edit.deletingPathExtension().appendingPathExtension("damaged.json")
                try? FileManager.default.removeItem(at: aside)
                try? FileManager.default.moveItem(at: edit, to: aside)
                errorMessage = "The saved edit of this photo is damaged. The photo opens without it."
            }
        }
        settings = loaded
        committed = loaded
        undoStack = []
        redoStack = []
        selectedMask = loaded.masks.first?.id
        rawURL = copy
        await develop()
    }

    func changeDecoder(_ kind: DecoderKind) async {
        guard kind != decoderKind, !isBusy else { return }
        decoderKind = kind
        save()
        await develop()
    }

    private func develop() async {
        guard let rawURL, let renderer, !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        let decoder = makeDecoder(), settings = self.settings
        let start = Date()
        do {
            let (linear, prepared) = try await Task.detached(priority: .userInitiated) {
                let linear = try decoder.decode(rawURL, size: .preview(2560), device: renderer.device)
                let prepared = try renderer.prepare(linear.texture, camera: linear.cameraJPEG, scale: linear.scale)
                try renderer.warm(prepared, settings: settings)
                return (linear, prepared)
            }.value
            image = prepared
            let notes = prepared.look.isFitted ? [] : ["The camera's look could not be measured, so a standard one is used."]
            status = ([Self.summary(linear, since: start)] + linear.warnings + notes).joined(separator: "\n")
        } catch {
            status = ""
            errorMessage = error.localizedDescription
        }
    }

    private func makeDecoder() -> any RawDecoder {
        decoderKind == .apple ? AppleDecoder() : LibRawDecoder()
    }

    /// Size, time and memory, for comparing the decoders.
    nonisolated private static func summary(_ image: LinearImage, since start: Date) -> String {
        let free = os_proc_available_memory() / 1_048_576
        return "\(image.version), \(image.texture.width) × \(image.texture.height), "
            + String(format: "%.2f s", Date().timeIntervalSince(start)) + (free > 0 ? ", \(free) MB free" : "")
    }

    // MARK: Crop

    var imageSize: (width: Double, height: Double) {
        (Double(image?.texture.width ?? 3), Double(image?.texture.height ?? 2))
    }

    // MARK: Masks

    var selectedMaskIndex: Int? { settings.masks.firstIndex { $0.id == selectedMask } }

    func addMask() {
        appendMask()
        commit()
    }

    private func appendMask() {
        guard settings.masks.count < EditSettings.maximumMasks else { return }
        let used = Set(settings.masks.map(\.name))
        let name = (1...).lazy.map { "Mask \($0)" }.first { !used.contains($0) }!
        let mask = Mask(name: name)
        settings.masks.append(mask)
        selectedMask = mask.id
        isPainting = true
        brush.erases = false
    }

    func deleteSelectedMask() {
        guard let index = selectedMaskIndex else { return }
        settings.masks.remove(at: index)
        selectedMask = settings.masks.last?.id
        commit()
    }

    private var lastStroke: Stroke? { selectedMaskIndex.flatMap { settings.masks[$0].strokes.last } }
    var hasStroke: Bool { lastStroke != nil }

    /// What the brush sliders show and change.
    var shownBrush: BrushSettings {
        get {
            guard changesLastStroke, let stroke = lastStroke else { return brush }
            return BrushSettings(size: stroke.radius * longEdgeOnScreen, feather: (1 - stroke.hardness) * 100,
                                 flow: stroke.flow * 100, opacity: stroke.opacity * 100, erases: stroke.erases)
        }
        set {
            guard changesLastStroke, let index = selectedMaskIndex, var stroke = lastStroke else {
                brush = newValue
                return
            }
            let old = shownBrush
            if newValue.size != old.size { stroke.radius = newValue.size / longEdgeOnScreen }
            stroke.hardness = 1 - newValue.feather / 100
            stroke.flow = newValue.flow / 100
            stroke.opacity = newValue.opacity / 100
            settings.masks[index].strokes[settings.masks[index].strokes.count - 1] = stroke
        }
    }

    /// Makes a mask if there is none. Both are one step for undo.
    func beginStroke(at point: Point) {
        commit()
        changesLastStroke = false
        if selectedMaskIndex == nil { appendMask() }
        guard let index = selectedMaskIndex else { return }
        settings.masks[index].strokes.append(Stroke(
            points: [point], radius: brush.size / longEdgeOnScreen, hardness: 1 - brush.feather / 100, flow: brush.flow / 100,
            opacity: brush.opacity / 100, erases: brush.erases))
    }

    func extendStroke(to points: [Point]) {
        guard let index = selectedMaskIndex, let last = settings.masks[index].strokes.indices.last else { return }
        settings.masks[index].strokes[last].points += points
    }

    func cancelStroke() {
        settings = committed
        if selectedMaskIndex == nil { selectedMask = settings.masks.last?.id }
    }

    // MARK: Export

    /// Develops the full-size photo and writes a JPEG to a temporary file.
    func makeJPEG() async -> URL? {
        guard let rawURL, let renderer, !isBusy else { return nil }
        commit()
        isBusy = true
        defer { isBusy = false }
        let decoder = makeDecoder(), settings = self.settings, options = exportOptions, look = image?.look
        // A name of its own, so that saving does not replace the JPEG of the camera or of another app.
        let file = URL.temporaryDirectory
            .appending(path: rawURL.deletingPathExtension().lastPathComponent + "-fuji-editor.jpg")
        do {
            let start = Date()
            let free = try await Task.detached(priority: .userInitiated) {
                let linear = try decoder.decode(rawURL, size: .full, device: renderer.device)
                let prepared = try renderer.prepare(linear.texture, camera: linear.cameraJPEG, look: look, scale: linear.scale)
                try JPEGExporter.export(prepared, settings: settings, options: options, metadataFrom: rawURL,
                                        renderer: renderer, to: file)
                return os_proc_available_memory() / 1_048_576
            }.value
            let report = String(format: "Last export %.1f s", Date().timeIntervalSince(start)) + (free > 0 ? ", \(free) MB free" : "")
            status = (status.split(separator: "\n").filter { !$0.hasPrefix("Last export") } + [Substring(report)]).joined(separator: "\n")
            return file
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }

    func exportToPhotos() async -> Bool {
        guard let file = await makeJPEG() else { return false }
        defer { try? FileManager.default.removeItem(at: file) }
        do {
            try await Self.saveToPhotos(file)
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    func exportToFolder() async -> Bool {
        guard let folder = exportFolder.url, let file = await makeJPEG() else { return false }
        defer { try? FileManager.default.removeItem(at: file) }
        do {
            // Not on the main thread, because iCloud Drive can take a while.
            try await Task.detached { try ExportFolder.add(file, to: folder) }.value
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    /// Not on the main actor, because Photos runs the change block on its own queue.
    nonisolated private static func saveToPhotos(_ file: URL) async throws {
        let access = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard access == .authorized || access == .limited else { throw PhotosAccessError() }
        try await PHPhotoLibrary.shared().performChanges {
            _ = PHAssetChangeRequest.creationRequestForAssetFromImage(atFileURL: file)
        }
    }

    /// Pixels of the export. Nil before a photo is open.
    var exportSize: (width: Int, height: Int)? {
        guard image != nil else { return nil }
        // The sizes of an X-E5 RAF, because the preview is smaller. LibRaw keeps a few more edge pixels.
        let (long, short) = decoderKind == .apple ? (7728.0, 5152.0) : (7752.0, 5178.0)
        let isWide = imageSize.width > imageSize.height
        let picture = settings.geometry.pictureSize(width: isWide ? long : short, height: isWide ? short : long)
        return exportOptions.size.pixels(width: picture.width, height: picture.height)
    }
}

struct SavedEdit: Codable {
    var settings: EditSettings
    var decoder: DecoderKind
}

struct PhotosAccessError: LocalizedError {
    var errorDescription: String? { "Allow Fuji Editor to add photos in Settings, then export again." }
}
