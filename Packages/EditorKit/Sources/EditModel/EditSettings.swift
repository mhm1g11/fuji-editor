/// How scene light becomes picture brightness, before any edit of the user's own.
public enum ToneCurve: String, Codable, Sendable {
    /// Contrast and brightness close to the JPEG that the camera makes.
    case camera
    /// Proportional to the light, with soft highlights. Dark and flat.
    case linear
}

/// Everything the user changed about a photo. The RAF itself is never touched.
public struct EditSettings: Equatable, Sendable {
    public static let maximumMasks = 8

    public var values: ParameterValues
    public var curves: Curves
    public var toneCurve: ToneCurve
    public var geometry: Geometry
    public var masks: [Mask]

    public init(_ values: ParameterValues = [:], curves: Curves = Curves(), toneCurve: ToneCurve = .camera,
                geometry: Geometry = Geometry(), masks: [Mask] = []) {
        self.values = values
        self.curves = curves
        self.toneCurve = toneCurve
        self.geometry = geometry
        self.masks = masks
    }

    /// The photo as developed, with the same crop. For the before view.
    public var before: EditSettings { EditSettings(toneCurve: toneCurve, geometry: geometry) }
}

extension EditSettings: Codable {
    private enum Key: CodingKey { case version, values, curves, toneCurve, geometry, masks }

    /// Parts that an older file does not have keep their default.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: Key.self)
        self.init(try c.decodeIfPresent(ParameterValues.self, forKey: .values) ?? [:],
                  curves: try c.decodeIfPresent(Curves.self, forKey: .curves) ?? Curves(),
                  toneCurve: try c.decodeIfPresent(ToneCurve.self, forKey: .toneCurve) ?? .camera,
                  geometry: try c.decodeIfPresent(Geometry.self, forKey: .geometry) ?? Geometry(),
                  masks: try c.decodeIfPresent([Mask].self, forKey: .masks) ?? [])
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: Key.self)
        try c.encode(1, forKey: .version)
        try c.encode(values, forKey: .values)
        try c.encode(curves, forKey: .curves)
        try c.encode(toneCurve, forKey: .toneCurve)
        try c.encode(geometry, forKey: .geometry)
        try c.encode(masks, forKey: .masks)
    }
}
