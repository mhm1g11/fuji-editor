import Foundation
import Observation

/// The folder for exports. The app keeps the right to write there, also after a restart.
@MainActor @Observable
final class ExportFolder {
    private(set) var url: URL?
    @ObservationIgnored private var isScoped = false
    private static let key = "exportFolder"

    init() {
        guard let bookmark = UserDefaults.standard.data(forKey: Self.key) else { return }
        var isStale = false
        guard let found = try? URL(resolvingBookmarkData: bookmark, bookmarkDataIsStale: &isStale) else { return }
        open(found)
        if isStale { save() }
    }

    /// Takes a folder from the file picker.
    func choose(_ new: URL) {
        open(new)
        save()
    }

    /// A bookmark follows a deleted folder into "Recently Deleted", where an export would be lost.
    var isReachable: Bool {
        guard let url, !url.pathComponents.contains(".Trash") else { return false }
        return (try? url.checkResourceIsReachable()) ?? false
    }

    private func open(_ new: URL) {
        if isScoped { url?.stopAccessingSecurityScopedResource() }
        isScoped = new.startAccessingSecurityScopedResource()
        url = new
    }

    private func save() {
        // Without a bookmark, the folder is still right until the app closes.
        UserDefaults.standard.set(try? url?.bookmarkData(), forKey: Self.key)
    }

    /// Copies a file into the folder. An existing file stays, and the new one gets a number.
    nonisolated static func add(_ file: URL, to folder: URL) throws {
        var coordination: NSError?, failure: Error?
        NSFileCoordinator().coordinate(writingItemAt: folder, options: [], error: &coordination) { folder in
            let name = file.deletingPathExtension().lastPathComponent, kind = file.pathExtension
            var target = folder.appending(path: file.lastPathComponent), number = 2
            while FileManager.default.fileExists(atPath: target.path) {
                target = folder.appending(path: "\(name)-\(number).\(kind)")
                number += 1
            }
            do { try FileManager.default.copyItem(at: file, to: target) } catch { failure = error }
        }
        if let error = failure ?? coordination { throw error }
    }
}

/// The folder of the last imported photo. The app may not read it, and only asks the file picker to start there.
enum ImportFolder {
    private static let key = "importFolder"

    static var url: URL? {
        UserDefaults.standard.string(forKey: key).map { URL(filePath: $0, directoryHint: .isDirectory) }
    }

    static func remember(folderOf file: URL) {
        UserDefaults.standard.set(file.deletingLastPathComponent().path, forKey: key)
    }
}
