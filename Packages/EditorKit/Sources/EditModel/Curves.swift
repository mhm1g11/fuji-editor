/// A point of a tone curve. Both values run from 0 (black) to 1 (white), as shown on screen.
public struct CurvePoint: Codable, Equatable, Sendable {
    public var x: Double
    public var y: Double
    public init(_ x: Double, _ y: Double) {
        self.x = x
        self.y = y
    }
}

public enum CurveChannel: String, CaseIterable, Codable, Sendable, Identifiable {
    case all, red, green, blue
    public var id: String { rawValue }
}

/// The user's own tone curves. An empty list of points is a straight line.
public struct Curves: Codable, Equatable, Sendable {
    public var all: [CurvePoint] = []
    public var red: [CurvePoint] = []
    public var green: [CurvePoint] = []
    public var blue: [CurvePoint] = []
    public init() {}

    public var isNeutral: Bool { self == Curves() }

    public subscript(_ channel: CurveChannel) -> [CurvePoint] {
        get {
            switch channel {
            case .all: all
            case .red: red
            case .green: green
            case .blue: blue
            }
        }
        set {
            switch channel {
            case .all: all = newValue
            case .red: red = newValue
            case .green: green = newValue
            case .blue: blue = newValue
            }
        }
    }

    /// The value of a curve at `x`. Smooth, and never overshoots between two points.
    /// The same curve as in CLook, which makes the tables for the photo.
    public static func evaluate(_ points: [CurvePoint], at x: Double) -> Double {
        let p = points.sorted { $0.x < $1.x }
        guard let first = p.first, let last = p.last, p.count > 1 else { return x }
        if x <= first.x { return first.y }
        if x >= last.x { return last.y }
        // Monotone cubic interpolation after Fritsch and Carlson.
        let slopes = zip(p, p.dropFirst()).map { ($1.y - $0.y) / max($1.x - $0.x, 1e-6) }
        var tangents = slopes + [slopes[slopes.count - 1]]
        for i in slopes.indices.dropFirst() {
            tangents[i] = slopes[i - 1] * slopes[i] <= 0 ? 0 : (slopes[i - 1] + slopes[i]) / 2
        }
        for i in slopes.indices {
            let length = (tangents[i] * tangents[i] + tangents[i + 1] * tangents[i + 1]).squareRoot(), limit = 3 * abs(slopes[i])
            if length > limit {
                tangents[i] *= limit / length
                tangents[i + 1] *= limit / length
            }
        }
        let i = p.lastIndex { $0.x <= x } ?? 0
        let h = max(p[i + 1].x - p[i].x, 1e-6), t = (x - p[i].x) / h
        let t2 = t * t, t3 = t2 * t
        let y = (2 * t3 - 3 * t2 + 1) * p[i].y + (t3 - 2 * t2 + t) * h * tangents[i]
            + (3 * t2 - 2 * t3) * p[i + 1].y + (t3 - t2) * h * tangents[i + 1]
        return min(max(y, 0), 1)
    }
}
