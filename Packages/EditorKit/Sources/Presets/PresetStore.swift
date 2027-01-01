import Foundation

/// Presets as one JSON file each in a local folder, so that they work offline.
/// `sync` keeps a second folder, such as one in iCloud Drive, equal to it.
/// Not locked inside, so use it from one queue only.
public final class PresetStore: @unchecked Sendable {
    public private(set) var presets: [Preset] = []
    /// Files that could not be read.
    public private(set) var problems: [String] = []

    private let folder: URL
    private var files: [UUID: URL] = [:]
    /// Presets that both folders had after the last sync. Without this, a deleted preset would return.
    private var syncedURL: URL { folder.appendingPathComponent(".synced") }

    public init(folder: URL) throws {
        self.folder = folder
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        reload()
    }

    public func reload() {
        problems = []
        let found = read(folder)
        presets = found.map(\.preset)
        files = Dictionary(found.map { ($0.preset.id, $0.url) }, uniquingKeysWith: { $1 })
        sort()
    }

    public func save(_ preset: Preset) throws {
        var preset = preset
        // Files store whole seconds.
        preset.modified = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
        try store(preset)
    }

    public func delete(_ id: UUID) throws {
        if let url = files[id] { try FileManager.default.removeItem(at: url) }
        files[id] = nil
        presets.removeAll { $0.id == id }
    }

    /// Exchanges new, changed and deleted presets with `other`. The newer version wins.
    public func sync(with other: URL) throws {
        problems = []
        let remote = Dictionary(read(other).map { ($0.preset.id, $0) }, uniquingKeysWith: { $0.preset.modified > $1.preset.modified ? $0 : $1 })
        let local = Dictionary(uniqueKeysWithValues: presets.map { ($0.id, $0) })
        let lines = (try? String(contentsOf: syncedURL, encoding: .utf8))?.split(separator: "\n").map(String.init) ?? []
        // The first line names the folder. Another folder starts from nothing, so that nothing is deleted.
        let synced = lines.first == other.path ? Set(lines.dropFirst().compactMap(UUID.init)) : []
        // A file that cannot be read now, for example because it is not downloaded, is not a deleted one.
        let isComplete = problems.isEmpty

        for id in Set(local.keys).union(remote.keys) {
            switch (local[id], remote[id]) {
            case let (mine?, theirs?):
                if theirs.preset.modified > mine.modified {
                    try store(theirs.preset)
                } else if mine.modified > theirs.preset.modified {
                    try write(mine, in: other, replacing: theirs.url)
                }
            case let (mine?, nil):
                if synced.contains(id) {
                    if isComplete { try delete(id) }
                } else {
                    try write(mine, in: other, replacing: nil)
                }
            case let (nil, theirs?):
                if synced.contains(id) {
                    try coordinate(theirs.url, .forDeleting) { try FileManager.default.removeItem(at: $0) }
                } else {
                    try store(theirs.preset)
                }
            case (nil, nil): break
            }
        }
        let kept = isComplete ? presets.map(\.id) : Array(synced.union(presets.map(\.id)))
        try ([other.path] + kept.map(\.uuidString)).joined(separator: "\n").write(to: syncedURL, atomically: true, encoding: .utf8)
    }

    private func store(_ preset: Preset) throws {
        files[preset.id] = try write(preset, in: folder, replacing: files[preset.id])
        presets.removeAll { $0.id == preset.id }
        presets.append(preset)
        sort()
    }

    private func sort() {
        presets.sort { ($0.category, $0.name).0 == ($1.category, $1.name).0
            ? $0.name.localizedStandardCompare($1.name) == .orderedAscending
            : $0.category.localizedStandardCompare($1.category) == .orderedAscending }
    }

    private func read(_ folder: URL) -> [(preset: Preset, url: URL)] {
        let urls: [URL]
        do {
            urls = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
        } catch {
            problems.append("\(folder.lastPathComponent): \(error.localizedDescription)")
            return []
        }
        return urls.filter { $0.pathExtension.lowercased() == "json" }.compactMap { url in
            do {
                var data = Data()
                // Coordinated reading downloads a file that is only in iCloud.
                try coordinate(url, nil) { data = try Data(contentsOf: $0) }
                var preset = try Preset.read(data)
                // A file written by hand may have no identifier. Store one, or each read would make a new preset.
                if !String(decoding: data, as: UTF8.self).localizedCaseInsensitiveContains(preset.id.uuidString) {
                    preset.modified = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
                    let completed = try preset.data()
                    try coordinate(url, .forReplacing) { try completed.write(to: $0, options: .atomic) }
                }
                return (preset, url)
            } catch {
                problems.append("\(url.lastPathComponent) is not a valid preset.")
                return nil
            }
        }
    }

    @discardableResult
    private func write(_ preset: Preset, in folder: URL, replacing old: URL?) throws -> URL {
        let safe = preset.name.components(separatedBy: CharacterSet(charactersIn: "/\\:?%*|\"<>").union(.newlines)).joined(separator: "-")
        let base = String(safe.drop { $0 == "." }.prefix(60))
        let url = folder.appendingPathComponent("\(base)-\(preset.id.uuidString.prefix(8)).json")
        let data = try preset.data()
        try coordinate(url, .forReplacing) { try data.write(to: $0, options: .atomic) }
        if let old, old.lastPathComponent != url.lastPathComponent {
            try coordinate(old, .forDeleting) { try FileManager.default.removeItem(at: $0) }
        }
        return url
    }

    /// Nil options read, all others write.
    private func coordinate(_ url: URL, _ writing: NSFileCoordinator.WritingOptions?, _ body: (URL) throws -> Void) throws {
        var outer: NSError?
        var inner: (any Error)?
        let accessor = { (url: URL) in do { try body(url) } catch { inner = error } }
        let coordinator = NSFileCoordinator()
        if let writing {
            coordinator.coordinate(writingItemAt: url, options: writing, error: &outer, byAccessor: accessor)
        } else {
            coordinator.coordinate(readingItemAt: url, options: [], error: &outer, byAccessor: accessor)
        }
        if let error = inner ?? outer { throw error }
    }
}
