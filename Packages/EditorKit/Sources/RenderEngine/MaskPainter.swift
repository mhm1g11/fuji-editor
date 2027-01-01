import EditModel
import Foundation
import Metal
import simd

/// Draws brush strokes into grayscale textures, one slice for each mask.
/// The strokes are the saved record. The textures can always be drawn again from them.
public final class MaskPainter {
    public let texture: MTLTexture

    private struct Brush {
        var first: SIMD2<Int32>
        var radius: Float
        var hardness: Float
        var opacity: Float
        var erases: UInt32
        var count: UInt32
    }

    private let renderer: Renderer
    private let width, height: Int
    /// Strokes of the live mask that are done, and the one that may still grow.
    private let finished, current: MTLTexture
    private var drawn: [[Stroke]?]
    private var liveSlice: Int?
    private var liveDabs = 0

    /// Takes the size of the photo. The masks are smaller, because brushes are soft.
    public init(_ renderer: Renderer, width: Int, height: Int) throws {
        let scale = min(1, 1536 / Double(max(width, height)))
        self.renderer = renderer
        self.width = max(1, Int((Double(width) * scale).rounded()))
        self.height = max(1, Int((Double(height) * scale).rounded()))
        finished = try renderer.makeTexture(.r32Float, self.width, self.height, storage: .private)
        current = try renderer.makeTexture(.rgba16Float, self.width, self.height, storage: .private)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .r8Unorm, width: self.width, height: self.height, mipmapped: false)
        descriptor.textureType = .type2DArray
        descriptor.arrayLength = EditSettings.maximumMasks
        descriptor.usage = [.shaderRead, .shaderWrite]
        descriptor.storageMode = .shared
        guard let texture = renderer.device.makeTexture(descriptor: descriptor) else {
            throw RenderError.failed("Not enough memory.")
        }
        self.texture = texture
        drawn = Array(repeating: nil, count: EditSettings.maximumMasks)
    }

    /// Brings the textures up to date. While a finger paints, only the new dabs are drawn.
    public func update(_ masks: [Mask]) {
        for (slice, mask) in masks.prefix(EditSettings.maximumMasks).enumerated() where drawn[slice] != mask.strokes {
            guard let buffer = renderer.queue.makeCommandBuffer(), let encoder = buffer.makeComputeCommandEncoder() else { return }
            if !extend(slice, to: mask.strokes, encoder) { redraw(slice, mask.strokes, encoder) }
            encoder.endEncoding()
            buffer.commit()
            drawn[slice] = mask.strokes
        }
    }

    /// Handles the live cases, which are more points, a next stroke and other brush values for the last stroke.
    private func extend(_ slice: Int, to strokes: [Stroke], _ encoder: MTLComputeCommandEncoder) -> Bool {
        guard liveSlice == slice, let old = drawn[slice], let last = old.last, let new = strokes.last else { return false }
        if strokes.count == old.count {
            guard strokes.dropLast() == old.dropLast() else { return false }
            var start = new
            start.points = last.points
            guard start == last, new.points.starts(with: last.points) else {
                encoder.setTexture(current, index: 0)
                renderer.dispatch(encoder, renderer.clearMask, width, height)
                paint(new, from: 0, slice: nil, encoder)
                show(new, slice, first: .zero, width: width, height: height, encoder)
                return true
            }
        } else if strokes.count == old.count + 1, strokes.dropLast().elementsEqual(old) {
            finish(last, encoder)
            liveDabs = 0
        } else {
            return false
        }
        paint(new, from: liveDabs, slice: slice, encoder)
        return true
    }

    private func redraw(_ slice: Int, _ strokes: [Stroke], _ encoder: MTLComputeCommandEncoder) {
        for target in [finished, current] {
            encoder.setTexture(target, index: 0)
            renderer.dispatch(encoder, renderer.clearMask, width, height)
        }
        liveSlice = slice
        liveDabs = 0
        for stroke in strokes.dropLast() {
            paint(stroke, from: 0, slice: nil, encoder)
            finish(stroke, encoder)
        }
        let last = strokes.last ?? Stroke()
        paint(last, from: 0, slice: nil, encoder)
        show(last, slice, first: .zero, width: width, height: height, encoder)
    }

    /// Draws the dabs after the first `start` ones, and shows them in `slice`.
    private func paint(_ stroke: Stroke, from start: Int, slice: Int?, _ encoder: MTLComputeCommandEncoder) {
        let all = dabs(stroke)
        liveDabs = all.count
        guard start < all.count else { return }
        let radius = self.radius(stroke)
        // Flow is what the stroke gains for each radius that it moves. The first dab counts as one radius.
        let flow = Float(min(max(stroke.flow, 0), 1)), step = 1 - pow(1 - flow, spacing(stroke) / radius)
        for chunk in stride(from: start, to: all.count, by: 16) {
            let part = Array(all[chunk..<min(chunk + 16, all.count)])
            let low = part.reduce(part[0]) { simd_min($0, $1) } - radius
            let high = part.reduce(part[0]) { simd_max($0, $1) } + radius
            let x0 = max(0, Int(low.x.rounded(.down))), y0 = max(0, Int(low.y.rounded(.down)))
            let x1 = min(width, Int(high.x.rounded(.up))), y1 = min(height, Int(high.y.rounded(.up)))
            guard x0 < x1, y0 < y1 else { continue }
            let first = SIMD2(Int32(x0), Int32(y0))
            let inked = part.enumerated().map { SIMD3($1, chunk + $0 == 0 ? flow : step) }
            var brush = self.brush(stroke, first: first, count: part.count)
            encoder.setTexture(current, index: 0)
            encoder.setBytes(&brush, length: MemoryLayout<Brush>.stride, index: 0)
            encoder.setBytes(inked, length: inked.count * MemoryLayout<SIMD3<Float>>.stride, index: 1)
            renderer.dispatch(encoder, renderer.paintDabs, x1 - x0, y1 - y0)
            if let slice { show(stroke, slice, first: first, width: x1 - x0, height: y1 - y0, encoder) }
        }
    }

    private func show(_ stroke: Stroke, _ slice: Int, first: SIMD2<Int32>, width: Int, height: Int,
                      _ encoder: MTLComputeCommandEncoder) {
        var brush = self.brush(stroke, first: first, count: 0), index = UInt32(slice)
        encoder.setTexture(finished, index: 0)
        encoder.setTexture(current, index: 1)
        encoder.setTexture(texture, index: 2)
        encoder.setBytes(&brush, length: MemoryLayout<Brush>.stride, index: 0)
        encoder.setBytes(&index, length: 4, index: 1)
        renderer.dispatch(encoder, renderer.showStroke, width, height)
    }

    /// Merges the current stroke and clears it for the next one.
    private func finish(_ stroke: Stroke, _ encoder: MTLComputeCommandEncoder) {
        var brush = self.brush(stroke, first: .zero, count: 0)
        encoder.setTexture(finished, index: 0)
        encoder.setTexture(current, index: 1)
        encoder.setBytes(&brush, length: MemoryLayout<Brush>.stride, index: 0)
        renderer.dispatch(encoder, renderer.finishStroke, width, height)
    }

    private func radius(_ stroke: Stroke) -> Float {
        max(1, Float(stroke.radius) * Float(max(width, height)))
    }

    private func spacing(_ stroke: Stroke) -> Float { max(0.5, radius(stroke) * 0.2) }

    private func brush(_ stroke: Stroke, first: SIMD2<Int32>, count: Int) -> Brush {
        Brush(first: first, radius: radius(stroke), hardness: Float(stroke.hardness),
              opacity: Float(stroke.opacity), erases: stroke.erases ? 1 : 0, count: UInt32(count))
    }

    /// Evenly spaced positions along the stroke. More points only add dabs at the end.
    private func dabs(_ stroke: Stroke) -> [SIMD2<Float>] {
        let size = SIMD2(Float(width), Float(height))
        let points = stroke.points.map { SIMD2(Float($0.x), Float($0.y)) * size }
        guard var previous = points.first else { return [] }
        let spacing = self.spacing(stroke)
        var result = [previous], rest = spacing
        for point in points.dropFirst() {
            let length = simd_distance(previous, point)
            guard length > 0 else { continue }
            var travelled = rest
            while travelled <= length {
                result.append(previous + (point - previous) * (travelled / length))
                travelled += spacing
            }
            rest = travelled - length
            previous = point
        }
        return result
    }
}
