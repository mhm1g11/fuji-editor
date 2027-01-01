/// How scene light becomes picture brightness, before any edit of the user's own.
public enum ToneCurve: String, Codable, Sendable {
    /// Contrast and brightness close to the JPEG that the camera makes.
    case camera
    /// Proportional to the light, with soft highlights. Dark and flat.
    case linear
}

/// Everything the user changed about a photo. The RAF itself is never touched.
/// Phase 1 holds exposure and white balance. Later phases add parameters here.
public struct EditSettings: Codable, Equatable, Sendable {
    /// Stops, -5 to 5.
    public var exposure: Double = 0
    /// Relative to the camera's white balance, -100 (cooler) to 100 (warmer).
    public var temperature: Double = 0
    /// Relative to the camera's white balance, -100 (greener) to 100 (more magenta).
    public var tint: Double = 0

    public var toneCurve = ToneCurve.camera

    public init(exposure: Double = 0, temperature: Double = 0, tint: Double = 0, toneCurve: ToneCurve = .camera) {
        self.exposure = exposure
        self.temperature = temperature
        self.tint = tint
        self.toneCurve = toneCurve
    }
}
