import Foundation

/// One movement of the brush. Positions are relative to the uncropped photo, from 0 to 1,
/// so a mask stays in place after cropping and can be drawn at any size.
public struct Stroke: Codable, Equatable, Sendable {
    public var points: [Point]
    /// Relative to the long edge of the photo.
    public var radius: Double
    /// Share of the radius at full strength, 0 to 1. The rest fades out.
    public var hardness: Double
    /// What the stroke gains for each radius that it moves, 0 to 1.
    public var flow: Double
    /// The most that one stroke can reach.
    public var opacity: Double
    public var erases: Bool

    public init(points: [Point] = [], radius: Double = 0.05, hardness: Double = 0.3, flow: Double = 0.6,
                opacity: Double = 1, erases: Bool = false) {
        self.points = points
        self.radius = radius
        self.hardness = hardness
        self.flow = flow
        self.opacity = opacity
        self.erases = erases
    }
}

public struct Mask: Codable, Equatable, Sendable, Identifiable {
    public var id: UUID
    public var name: String
    public var strokes: [Stroke]
    /// Only `Parameter.local` has an effect here.
    public var values: ParameterValues
    public var isVisible: Bool
    public var isInverted: Bool

    public init(id: UUID = UUID(), name: String, strokes: [Stroke] = [], values: ParameterValues = [:],
                isVisible: Bool = true, isInverted: Bool = false) {
        self.id = id
        self.name = name
        self.strokes = strokes
        self.values = values
        self.isVisible = isVisible
        self.isInverted = isInverted
    }
}
