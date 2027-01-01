import EditModel
import Foundation

/// A named set of parameters. It changes only what it contains.
public struct Preset: Equatable, Sendable, Identifiable {
    public var id: UUID
    public var name: String
    public var category: String
    public var isFavorite: Bool
    public var modified: Date
    public var values: ParameterValues
    /// Nil leaves the curves as they are.
    public var curves: Curves?

    public init(id: UUID = UUID(), name: String, category: String = Preset.defaultCategory, isFavorite: Bool = false,
                modified: Date = Date(), values: ParameterValues, curves: Curves? = nil) {
        self.id = id
        self.name = name
        self.category = category
        self.isFavorite = isFavorite
        self.modified = modified
        self.values = values
        self.curves = curves
    }

    public static let defaultCategory = "My presets"

    /// Values that depend on the single photo, so most presets leave them out.
    public static let perPhoto: [Parameter] = [.exposure, .temperature, .tint]

    /// Saves the look of an edit. Every other slider is stored too, also at 0, so that the
    /// preset gives the same look on top of any edit.
    public init(name: String, category: String, from settings: EditSettings, includesPerPhoto: Bool) {
        var stored: [Parameter: Double] = [:]
        for parameter in Parameter.allCases where includesPerPhoto || !Self.perPhoto.contains(parameter) {
            stored[parameter] = settings.values[parameter]
        }
        self.init(name: name, category: category, values: ParameterValues(stored), curves: settings.curves)
    }

    public func applied(to settings: EditSettings) -> EditSettings {
        var result = settings
        for (parameter, value) in values.stored { result.values[parameter] = value }
        if let curves { result.curves = curves }
        return result
    }
}

extension Preset: Codable {
    private enum Key: CodingKey { case format, id, name, category, favorite, modified, values, curves }

    /// Only the name and the values are needed, so that a preset can be written by hand.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: Key.self)
        self.init(id: try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID(),
                  name: try c.decode(String.self, forKey: .name),
                  category: try c.decodeIfPresent(String.self, forKey: .category) ?? Self.defaultCategory,
                  isFavorite: try c.decodeIfPresent(Bool.self, forKey: .favorite) ?? false,
                  modified: try c.decodeIfPresent(Date.self, forKey: .modified) ?? Date(timeIntervalSince1970: 0),
                  values: try c.decode(ParameterValues.self, forKey: .values),
                  curves: try c.decodeIfPresent(Curves.self, forKey: .curves))
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: Key.self)
        try c.encode(1, forKey: .format)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(category, forKey: .category)
        try c.encode(isFavorite, forKey: .favorite)
        try c.encode(modified, forKey: .modified)
        try c.encode(values, forKey: .values)
        try c.encodeIfPresent(curves, forKey: .curves)
    }

    public static func read(_ data: Data) throws -> Preset {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(Preset.self, from: data)
    }

    public func data() throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(self)
    }
}
