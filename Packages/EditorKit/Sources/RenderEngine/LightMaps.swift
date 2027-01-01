import Foundation

/// Small maps of a photo, computed once. They describe large areas, so they can be coarse.
struct LightMaps {
    /// Four values per pixel. 0 and 1 are the slope and offset of a guided filter on log light,
    /// 2 is the share of haze, 3 is unused.
    var pixels: [Float]
    /// Colour of the haze, or of the brightest area in a clear photo.
    var airlight: SIMD3<Float>

    /// `source` holds linear RGBA, row by row.
    init(source: [SIMD4<Float>], width: Int, height: Int) {
        let radius = max(2, max(width, height) / 40)
        let light = source.map { p in
            log2(max(0.2627 * p.x + 0.6780 * p.y + 0.0593 * p.z, 0.00006))
        }
        // Guided filter after He et al. Differences well above half a stop count as edges.
        let edge: Float = 0.3
        let mean = Self.blur(light, width, height, radius)
        let meanSquare = Self.blur(light.map { $0 * $0 }, width, height, radius)
        var slope = [Float](repeating: 0, count: light.count), offset = slope
        for i in light.indices {
            let variance = max(0, meanSquare[i] - mean[i] * mean[i])
            slope[i] = variance / (variance + edge)
            offset[i] = mean[i] * (1 - slope[i])
        }
        slope = Self.blur(slope, width, height, radius)
        offset = Self.blur(offset, width, height, radius)

        // Haze lifts the darkest channel everywhere, after He et al.
        let darkest = source.map { max(0, min($0.x, $0.y, $0.z)) }
        let dark = Self.blur(Self.minimum(darkest, width, height, max(1, radius / 2)), width, height, radius)
        let limit = dark.sorted()[dark.count * 99 / 100]
        var sum = SIMD3<Float>(), count: Float = 0
        for i in dark.indices where dark[i] >= limit {
            sum += SIMD3(source[i].x, source[i].y, source[i].z)
            count += 1
        }
        airlight = (sum / max(count, 1)).clamped(lowerBound: .init(repeating: 1e-4), upperBound: .init(repeating: 16))
        let floor = airlight.min()

        pixels = [Float](repeating: 0, count: light.count * 4)
        for i in light.indices {
            pixels[i * 4] = slope[i]
            pixels[i * 4 + 1] = offset[i]
            pixels[i * 4 + 2] = min(1, dark[i] / floor)
        }
    }

    /// Mean over a square, with the edge pixels left out of the count.
    private static func blur(_ input: [Float], _ w: Int, _ h: Int, _ r: Int) -> [Float] {
        pass(pass(input, w, h, r, lines: h, along: 1, across: w), w, h, r, lines: w, along: w, across: 1)
    }

    private static func pass(_ input: [Float], _ w: Int, _ h: Int, _ r: Int,
                             lines: Int, along: Int, across: Int) -> [Float] {
        let length = w * h / lines
        var output = input
        input.withUnsafeBufferPointer { a in
            output.withUnsafeMutableBufferPointer { b in
                for line in 0..<lines {
                    let start = line * across
                    var sum: Float = 0, count: Float = 0
                    for i in 0..<min(r, length) { sum += a[start + i * along]; count += 1 }
                    for i in 0..<length {
                        if i + r < length { sum += a[start + (i + r) * along]; count += 1 }
                        if i - r - 1 >= 0 { sum -= a[start + (i - r - 1) * along]; count -= 1 }
                        b[start + i * along] = sum / count
                    }
                }
            }
        }
        return output
    }

    private static func minimum(_ input: [Float], _ w: Int, _ h: Int, _ r: Int) -> [Float] {
        var rows = input, output = input
        for y in 0..<h {
            for x in 0..<w {
                var m = Float.infinity
                for i in max(0, x - r)...min(w - 1, x + r) { m = min(m, input[y * w + i]) }
                rows[y * w + x] = m
            }
        }
        for y in 0..<h {
            for x in 0..<w {
                var m = Float.infinity
                for i in max(0, y - r)...min(h - 1, y + r) { m = min(m, rows[i * w + x]) }
                output[y * w + x] = m
            }
        }
        return output
    }
}
