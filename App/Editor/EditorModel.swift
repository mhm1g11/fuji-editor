import EditModel
import Exporting
import Foundation
import Observation
import os
import Photos
import RawDecoding
import RenderEngine

@MainActor @Observable
final class EditorModel {
    var settings = EditSettings()
    var decoderKind = DecoderKind.apple
    private(set) var preview: LinearImage?
    private(set) var fileName: String?
    private(set) var status = ""
    private(set) var isBusy = false
    var errorMessage: String?

    let renderer: Renderer?
    private var rawURL: URL?

    init() {
        renderer = try? Renderer()
        if renderer == nil { errorMessage = "This device cannot run the editor's GPU code." }
    }

    /// Copies the RAF into the app, so that the original stays where it is, untouched.
    func open(_ picked: URL) async {
        let scoped = picked.startAccessingSecurityScopedResource()
        defer { if scoped { picked.stopAccessingSecurityScopedResource() } }
        do {
            let copy = try await Task.detached { () throws -> URL in
                let folder = URL.documentsDirectory.appending(path: "Originals", directoryHint: .isDirectory)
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
            rawURL = copy
            fileName = picked.lastPathComponent
            settings = EditSettings()
            await develop()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func develop() async {
        guard let rawURL, let renderer, !isBusy else { return }
        isBusy = true
        status = "Developing"
        defer { isBusy = false }
        let decoder = makeDecoder()
        let start = Date()
        do {
            let image = try await Task.detached(priority: .userInitiated) {
                try decoder.decode(rawURL, size: .preview(2560), device: renderer.device)
            }.value
            preview = image
            status = ([Self.summary(image, since: start)] + image.warnings).joined(separator: "\n")
        } catch {
            status = ""
            errorMessage = error.localizedDescription
        }
    }

    func export() async {
        guard let rawURL, let renderer, !isBusy else { return }
        isBusy = true
        status = "Exporting"
        defer { isBusy = false }
        let decoder = makeDecoder(), settings = self.settings
        let start = Date()
        let file = URL.temporaryDirectory
            .appending(path: rawURL.deletingPathExtension().lastPathComponent).appendingPathExtension("jpg")
        do {
            let summary = try await Task.detached(priority: .userInitiated) {
                let image = try decoder.decode(rawURL, size: .full, device: renderer.device)
                try JPEGExporter.export(image.texture, settings: settings, metadataFrom: rawURL, quality: 0.92,
                                        renderer: renderer, to: file)
                return Self.summary(image, since: start)
            }.value
            try await Self.saveToPhotos(file)
            try? FileManager.default.removeItem(at: file)
            status = "Saved to Photos\n" + summary
        } catch {
            status = ""
            errorMessage = error.localizedDescription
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

    private func makeDecoder() -> any RawDecoder {
        decoderKind == .apple ? AppleDecoder() : LibRawDecoder()
    }

    /// Size, time and memory, for the phase 1 decoder report.
    nonisolated private static func summary(_ image: LinearImage, since start: Date) -> String {
        let free = os_proc_available_memory() / 1_048_576
        return "\(image.version), \(image.texture.width) × \(image.texture.height), "
            + String(format: "%.2f s", Date().timeIntervalSince(start)) + ", \(free) MB free"
    }
}

struct PhotosAccessError: LocalizedError {
    var errorDescription: String? { "Allow Fuji Editor to add photos in Settings, then export again." }
}
