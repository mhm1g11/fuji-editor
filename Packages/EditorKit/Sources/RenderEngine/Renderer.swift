import CoreGraphics
import EditModel
import Foundation
import Metal
import simd

public enum OutputSpace: Sendable {
    case displayP3, sRGB
    public var cgColorSpace: CGColorSpace {
        CGColorSpace(name: self == .sRGB ? CGColorSpace.sRGB : CGColorSpace.displayP3)!
    }
    var fromRec2020: simd_float3x3 {
        (self == .sRGB ? ColorMath.sRGBToXYZ : ColorMath.p3ToXYZ).inverse * ColorMath.rec2020ToXYZ
    }
}

public enum RenderError: LocalizedError {
    case noGPU, failed(String)
    public var errorDescription: String? {
        switch self {
        case .noGPU: "This device has no usable GPU."
        case .failed(let message): "Rendering failed. \(message)"
        }
    }
}

/// A decoded photo with the small maps that some adjustments need.
public struct PreparedImage: @unchecked Sendable {
    public let texture: MTLTexture
    let maps: MTLTexture
    let airlight: SIMD3<Float>
}

/// Working memory of one view or one export. Not shared between threads.
public final class RenderScratch {
    var tile: MTLTexture?
    public init() {}
}

/// Runs the edit pipeline. The preview and the export both use `encode`.
public final class Renderer: @unchecked Sendable {
    public let device: MTLDevice
    let queue: MTLCommandQueue
    private let shrink, resample, develop: MTLComputePipelineState
    let clearMask, paintDabs, showStroke, finishStroke: MTLComputePipelineState
    private let noMasks: MTLTexture

    private static let margin = 3
    private static let maskStride = 16

    private struct Params {
        var toOutput: simd_float3x3
        var toCone: simd_float3x3
        var fromCone: simd_float3x3
        var toLMS: simd_float3x3
        var fromLMS: simd_float3x3
        var airlight: SIMD4<Float>
        var grade: (SIMD4<Float>, SIMD4<Float>, SIMD4<Float>)
        var origin: SIMD2<Float>
        var axisX: SIMD2<Float>
        var axisY: SIMD2<Float>
        var frame: SIMD2<Float>
        var offset: SIMD2<Float>
        var pixelScale: Float
        var sharpening: Float
        var noiseReduction: Float
        var grain: Float
        var grainSize: Float
        var vignette: Float
        var cameraTone: UInt32
        var hasCurves: UInt32
        var hasMixer: UInt32
        var maskCount: UInt32
        var overlay: Int32
    }

    public init() throws {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
            throw RenderError.noGPU
        }
        self.device = device
        self.queue = queue
        let library = try device.makeLibrary(source: shaderSource, options: nil)
        func pipeline(_ name: String) throws -> MTLComputePipelineState {
            guard let function = library.makeFunction(name: name) else { throw RenderError.failed("Missing shader.") }
            return try device.makeComputePipelineState(function: function)
        }
        shrink = try pipeline("shrink")
        resample = try pipeline("resample")
        develop = try pipeline("develop")
        clearMask = try pipeline("clearMask")
        paintDabs = try pipeline("paintDabs")
        showStroke = try pipeline("showStroke")
        finishStroke = try pipeline("finishStroke")

        let empty = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: 1, height: 1, mipmapped: false)
        empty.textureType = .type2DArray
        empty.arrayLength = EditSettings.maximumMasks
        empty.usage = .shaderRead
        guard let noMasks = device.makeTexture(descriptor: empty) else { throw RenderError.noGPU }
        self.noMasks = noMasks
    }

    public func makeCommandBuffer() -> MTLCommandBuffer? { queue.makeCommandBuffer() }

    func makeTexture(_ format: MTLPixelFormat, _ width: Int, _ height: Int, storage: MTLStorageMode = .shared) throws -> MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: format, width: width, height: height, mipmapped: false)
        descriptor.usage = [.shaderRead, .shaderWrite]
        descriptor.storageMode = storage
        guard let texture = device.makeTexture(descriptor: descriptor) else { throw RenderError.failed("Not enough memory.") }
        return texture
    }

    func dispatch(_ encoder: MTLComputeCommandEncoder, _ pipeline: MTLComputePipelineState, _ width: Int, _ height: Int) {
        encoder.setComputePipelineState(pipeline)
        let w = pipeline.threadExecutionWidth
        encoder.dispatchThreadgroups(MTLSize(width: (width + w - 1) / w, height: (height + 7) / 8, depth: 1),
                                     threadsPerThreadgroup: MTLSize(width: w, height: 8, depth: 1))
    }

    /// Measures local brightness and haze. Needed once for each decoded photo.
    public func prepare(_ source: MTLTexture) throws -> PreparedImage {
        let scale = min(1, 512 / Double(max(source.width, source.height)))
        let w = max(1, Int((Double(source.width) * scale).rounded()))
        let h = max(1, Int((Double(source.height) * scale).rounded()))
        let small = try makeTexture(.rgba32Float, w, h)
        guard let buffer = queue.makeCommandBuffer(), let encoder = buffer.makeComputeCommandEncoder() else {
            throw RenderError.failed("No command buffer.")
        }
        encoder.setTexture(source, index: 0)
        encoder.setTexture(small, index: 1)
        dispatch(encoder, shrink, w, h)
        encoder.endEncoding()
        buffer.commit()
        buffer.waitUntilCompleted()
        if let error = buffer.error { throw RenderError.failed(error.localizedDescription) }

        var pixels = [SIMD4<Float>](repeating: .zero, count: w * h)
        small.getBytes(&pixels, bytesPerRow: w * 16, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
        let result = LightMaps(source: pixels, width: w, height: h)
        let maps = try makeTexture(.rgba16Float, w, h)
        let half = result.pixels.map { Float16($0) }
        half.withUnsafeBytes {
            maps.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: w * 8)
        }
        return PreparedImage(texture: source, maps: maps, airlight: result.airlight)
    }

    /// Draws part of the edited photo into `output`.
    /// - Parameters:
    ///   - frame: Size of the whole cropped photo in output pixels.
    ///   - offset: Position of `output` within that frame. Pixels outside the photo turn black.
    ///   - masks: Textures from a `MaskPainter` that has drawn `settings.masks`.
    ///   - overlay: Index of a mask to show in red.
    public func encode(_ image: PreparedImage, to output: MTLTexture, settings: EditSettings, space: OutputSpace,
                       frame: SIMD2<Float>, offset: SIMD2<Float> = .zero, masks: MTLTexture? = nil,
                       overlay: Int? = nil, scratch: RenderScratch, in buffer: MTLCommandBuffer) throws {
        let margin = Self.margin
        let w = output.width + 2 * margin, h = output.height + 2 * margin
        if scratch.tile?.width != w || scratch.tile?.height != h {
            scratch.tile = nil
            scratch.tile = try makeTexture(.rgba16Float, w, h, storage: .private)
        }
        guard let tile = scratch.tile, let encoder = buffer.makeComputeCommandEncoder() else {
            throw RenderError.failed("No command buffer.")
        }
        let values = settings.values
        func amount(_ parameter: Parameter) -> Float { Float(values[parameter] / 100) }
        func shaderValue(_ parameter: Parameter, in values: ParameterValues) -> Float {
            Float(parameter == .exposure ? values[parameter] : values[parameter] / 100)
        }
        func tint(_ hue: Parameter, _ strength: Parameter) -> SIMD4<Float> {
            let angle = Float(values[hue] * .pi / 180), s = amount(strength) * 0.1
            return SIMD4(cos(angle) * s, sin(angle) * s, 0, 0)
        }

        let size = (width: Double(image.texture.width), height: Double(image.texture.height))
        func corner(_ x: Double, _ y: Double) -> SIMD2<Float> {
            let p = settings.geometry.sourcePoint(Point(x, y), width: size.width, height: size.height)
            return SIMD2(Float(p.x), Float(p.y))
        }
        let origin = corner(0, 0)
        let cropped = settings.geometry.croppedSize(width: size.width, height: size.height)

        var global = Parameter.local.map { shaderValue($0, in: values) }
        let used = masks == nil ? [] : Array(settings.masks.prefix(EditSettings.maximumMasks))
        var local = [Float](repeating: 0, count: Self.maskStride * EditSettings.maximumMasks)
        for (m, mask) in used.enumerated() {
            for (k, parameter) in Parameter.local.enumerated() {
                local[m * Self.maskStride + k] = shaderValue(parameter, in: mask.values)
            }
            local[m * Self.maskStride + 12] = mask.isVisible ? 1 : 0
            local[m * Self.maskStride + 13] = mask.isInverted ? 1 : 0
        }
        var mixer = MixerColor.allCases.map { SIMD4(amount($0.hue), amount($0.saturation), amount($0.luminance), 0) }
        var curves = settings.curves.isNeutral ? [SIMD4<Float>.zero] : Self.table(settings.curves)
        let grade = (tint(.shadowTintHue, .shadowTintAmount), tint(.midtoneTintHue, .midtoneTintAmount),
                     tint(.highlightTintHue, .highlightTintAmount))
        let hasMixer = mixer.contains { $0 != .zero } || [grade.0, grade.1, grade.2].contains { $0 != .zero }

        let toCone = ColorMath.bradford * ColorMath.rec2020ToXYZ
        let toLMS = ColorMath.xyzToLMS * ColorMath.rec2020ToXYZ
        var params = Params(
            toOutput: space.fromRec2020, toCone: toCone, fromCone: toCone.inverse, toLMS: toLMS, fromLMS: toLMS.inverse,
            airlight: SIMD4(image.airlight, 0), grade: grade,
            origin: origin, axisX: corner(1, 0) - origin, axisY: corner(0, 1) - origin, frame: frame, offset: offset,
            pixelScale: Float(cropped.width) / max(frame.x, 1),
            sharpening: amount(.sharpening), noiseReduction: amount(.noiseReduction),
            grain: amount(.grain), grainSize: amount(.grainSize), vignette: amount(.vignette),
            cameraTone: settings.toneCurve == .camera ? 1 : 0, hasCurves: settings.curves.isNeutral ? 0 : 1,
            hasMixer: hasMixer ? 1 : 0, maskCount: UInt32(used.count),
            overlay: Int32(overlay.flatMap { $0 < used.count ? $0 : nil } ?? -1))

        encoder.setBytes(&params, length: MemoryLayout<Params>.stride, index: 0)
        encoder.setTexture(image.texture, index: 0)
        encoder.setTexture(tile, index: 1)
        dispatch(encoder, resample, w, h)

        encoder.setTexture(tile, index: 0)
        encoder.setTexture(output, index: 1)
        encoder.setTexture(image.maps, index: 2)
        encoder.setTexture(masks ?? noMasks, index: 3)
        encoder.setBytes(&global, length: global.count * 4, index: 1)
        encoder.setBytes(&local, length: local.count * 4, index: 2)
        encoder.setBytes(&mixer, length: mixer.count * 16, index: 3)
        encoder.setBytes(&curves, length: curves.count * 16, index: 4)
        dispatch(encoder, develop, output.width, output.height)
        encoder.endEncoding()
    }

    /// 256 steps, with the curve for all channels applied before the single ones.
    private static func table(_ curves: Curves) -> [SIMD4<Float>] {
        (0..<256).map { i in
            let x = Curves.evaluate(curves.all, at: Double(i) / 255)
            return SIMD4(Float(Curves.evaluate(curves.red, at: x)), Float(Curves.evaluate(curves.green, at: x)),
                         Float(Curves.evaluate(curves.blue, at: x)), 0)
        }
    }

    /// Renders the cropped photo at `width` by `height`, a strip of rows at a time, so only the
    /// 8-bit result is held whole. Without a size, one output pixel is one source pixel.
    public func renderImage(_ image: PreparedImage, settings: EditSettings, space: OutputSpace,
                            size: (width: Int, height: Int)? = nil) throws -> CGImage {
        let natural = settings.geometry.croppedSize(width: Double(image.texture.width), height: Double(image.texture.height))
        let width = size?.width ?? max(1, Int(natural.width.rounded()))
        let height = size?.height ?? max(1, Int(natural.height.rounded()))
        let rows = 512
        let strip = try makeTexture(.rgba8Unorm, width, min(rows, height))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                      space: space.cgColorSpace, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
              let base = context.data else { throw RenderError.failed("Not enough memory.") }

        var masks: MTLTexture?
        if !settings.masks.isEmpty {
            let painter = try MaskPainter(self, width: image.texture.width, height: image.texture.height)
            painter.update(settings.masks)
            masks = painter.texture
        }
        let scratch = RenderScratch()
        for y in stride(from: 0, to: height, by: rows) {
            guard let buffer = queue.makeCommandBuffer() else { throw RenderError.failed("No command buffer.") }
            try encode(image, to: strip, settings: settings, space: space,
                       frame: SIMD2(Float(width), Float(height)), offset: SIMD2(0, Float(y)),
                       masks: masks, scratch: scratch, in: buffer)
            buffer.commit()
            buffer.waitUntilCompleted()
            if let error = buffer.error { throw RenderError.failed(error.localizedDescription) }
            strip.getBytes(base + y * width * 4, bytesPerRow: width * 4,
                           from: MTLRegionMake2D(0, 0, width, min(rows, height - y)), mipmapLevel: 0)
        }
        guard let result = context.makeImage() else { throw RenderError.failed("No image.") }
        return result
    }
}
