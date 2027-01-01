import Foundation

public struct Point: Codable, Equatable, Sendable {
    public var x: Double
    public var y: Double
    public init(_ x: Double, _ y: Double) {
        self.x = x
        self.y = y
    }
}

public struct CropRect: Codable, Equatable, Sendable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double
    public init(x: Double = 0, y: Double = 0, width: Double = 1, height: Double = 1) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
}

public enum CropAspect: String, CaseIterable, Codable, Sendable, Identifiable {
    case free
    /// The whole photo in the middle of a white square, with bars on two sides.
    case whiteSquare
    case square, original, fourFive, threeFour, sixteenNine
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .free: "Free"
        case .whiteSquare: "White square"
        case .original: "3:2"
        case .square: "1:1 crop"
        case .fourFive: "4:5"
        case .threeFour: "3:4"
        case .sixteenNine: "16:9"
        }
    }
    /// Long edge divided by short edge.
    var ratio: Double? {
        switch self {
        case .free, .whiteSquare: nil
        case .original: 3.0 / 2
        case .square: 1
        case .fourFive: 5.0 / 4
        case .threeFour: 4.0 / 3
        case .sixteenNine: 16.0 / 9
        }
    }
    /// The orientation people expect when they pick this format. Nil follows the photo.
    var prefersPortrait: Bool? {
        switch self {
        case .fourFive, .threeFour: true
        case .sixteenNine: false
        default: nil
        }
    }
}

/// Crop, rotation and straightening. The order is quarter turns, mirror, straighten, crop.
public struct Geometry: Codable, Equatable, Sendable {
    /// Clockwise, 0 to 3.
    public var quarterTurns = 0
    public var isMirrored = false
    /// Degrees, -45 to 45, clockwise.
    public var straighten: Double = 0
    /// Part of the turned photo that stays, from 0 to 1.
    public var crop = CropRect()
    public var aspect = CropAspect.free
    public var isPortrait = false

    public init() {}

    /// Size of the whole photo after the quarter turns.
    public func turnedSize(width: Double, height: Double) -> (width: Double, height: Double) {
        quarterTurns % 2 == 0 ? (width, height) : (height, width)
    }

    /// Size of the cropped photo in source pixels.
    public func croppedSize(width: Double, height: Double) -> (width: Double, height: Double) {
        let turned = turnedSize(width: width, height: height)
        return (crop.width * turned.width, crop.height * turned.height)
    }

    /// Size of the finished picture in source pixels, with the white bars.
    public func pictureSize(width: Double, height: Double) -> (width: Double, height: Double) {
        let cropped = croppedSize(width: width, height: height), side = max(cropped.width, cropped.height)
        if aspect == .whiteSquare { return (side, side) }
        // The crop was set on a smaller copy, whose sides are rounded. That must not make a square one pixel too long.
        guard let ratio = lockedRatio, abs(cropped.width / cropped.height / ratio - 1) < 0.005 else { return cropped }
        return cropped.width < cropped.height * ratio ? (cropped.width, cropped.width / ratio) : (cropped.height * ratio, cropped.height)
    }

    /// Width divided by height that the crop is held to. Nil when it is free.
    public var lockedRatio: Double? {
        aspect.ratio.map { isPortrait ? 1 / $0 : $0 }
    }

    /// Where a point of the cropped photo lies in the source. Both run from 0 to 1, from the top left.
    public func sourcePoint(_ point: Point, width: Double, height: Double) -> Point {
        let (w, h) = turnedSize(width: width, height: height)
        let qx = (crop.x + point.x * crop.width - 0.5) * w
        let qy = (crop.y + point.y * crop.height - 0.5) * h
        let angle = -straighten * .pi / 180
        var x = (qx * cos(angle) - qy * sin(angle)) / w + 0.5
        var y = (qx * sin(angle) + qy * cos(angle)) / h + 0.5
        if isMirrored { x = 1 - x }
        for _ in 0..<quarterTurns { (x, y) = (y, 1 - x) }
        return Point(x, y)
    }

    /// True when the crop holds no empty corner.
    public func fits(width: Double, height: Double) -> Bool {
        let c = crop, e = 1e-6
        guard c.x >= -e, c.y >= -e, c.x + c.width <= 1 + e, c.y + c.height <= 1 + e, c.width > 0, c.height > 0 else {
            return false
        }
        return [Point(0, 0), Point(1, 0), Point(0, 1), Point(1, 1)].allSatisfy {
            let p = sourcePoint($0, width: width, height: height)
            return p.x >= -e && p.x <= 1 + e && p.y >= -e && p.y <= 1 + e
        }
    }

    /// Shrinks the crop around its centre until no empty corner is left.
    public mutating func constrain(width: Double, height: Double) {
        guard !fits(width: width, height: height) else { return }
        let old = crop
        var centre = Point(old.x + old.width / 2, old.y + old.height / 2)
        func scaled(_ s: Double) -> CropRect {
            CropRect(x: centre.x - old.width * s / 2, y: centre.y - old.height * s / 2,
                     width: old.width * s, height: old.height * s)
        }
        crop = scaled(0.05)
        if !fits(width: width, height: height) { centre = Point(0.5, 0.5) }
        var low = 0.0, high = 1.0
        for _ in 0..<30 {
            let middle = (low + high) / 2
            crop = scaled(middle)
            if fits(width: width, height: height) { low = middle } else { high = middle }
        }
        crop = scaled(low)
    }

    /// Picks a format and makes the crop as large as it can be.
    public mutating func setAspect(_ new: CropAspect, portrait: Bool? = nil, width: Double, height: Double) {
        let (w, h) = turnedSize(width: width, height: height)
        aspect = new
        isPortrait = portrait ?? new.prefersPortrait ?? (h > w)
        crop = CropRect()
        if let ratio = lockedRatio {
            crop.height = w / ratio / h
            if crop.height > 1 {
                crop.height = 1
                crop.width = h * ratio / w
            }
            crop.x = (1 - crop.width) / 2
            crop.y = (1 - crop.height) / 2
        }
        constrain(width: width, height: height)
    }

    /// Turns the photo clockwise and keeps the same part of it.
    public mutating func turn() {
        quarterTurns = (quarterTurns + 1) % 4
        // A mirrored photo turns the same way on screen, because the mirror is applied after the turn.
        if isMirrored { quarterTurns = (quarterTurns + 2) % 4 }
        crop = CropRect(x: 1 - crop.y - crop.height, y: crop.x, width: crop.height, height: crop.width)
        isPortrait.toggle()
    }

    public mutating func mirror() {
        isMirrored.toggle()
        straighten = -straighten
        crop.x = 1 - crop.x - crop.width
    }

    /// Moves the crop as far towards `target` as the edges of the photo allow.
    public mutating func approach(_ target: CropRect, width: Double, height: Double) {
        let start = crop
        func blend(_ t: Double, x: Bool, y: Bool) -> CropRect {
            CropRect(x: start.x + (x ? t : 0) * (target.x - start.x), y: start.y + (y ? t : 0) * (target.y - start.y),
                     width: start.width + t * (target.width - start.width),
                     height: start.height + t * (target.height - start.height))
        }
        // When only the position changes, the crop can slide along an edge.
        let slides = target.width == start.width && target.height == start.height
        for (x, y) in slides ? [(true, true), (true, false), (false, true)] : [(true, true)] {
            var low = 0.0, high = 1.0
            crop = blend(1, x: x, y: y)
            if fits(width: width, height: height) { return }
            for _ in 0..<12 {
                let middle = (low + high) / 2
                crop = blend(middle, x: x, y: y)
                if fits(width: width, height: height) { low = middle } else { high = middle }
            }
            crop = blend(low, x: x, y: y)
            if low > 0.01 { return }
        }
    }
}
