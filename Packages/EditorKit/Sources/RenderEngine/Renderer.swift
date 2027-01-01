import CLook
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
    var toXYZ: simd_float3x3 { self == .sRGB ? ColorMath.sRGBToXYZ : ColorMath.p3ToXYZ }
    var fromRec2020: simd_float3x3 { toXYZ.inverse * ColorMath.rec2020ToXYZ }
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

/// Working memory of one view or one export. Not shared between threads.
public final class RenderScratch {
    var tile: MTLTexture?
    /// What `tile` holds. Most sliders do not change it.
    var content: Content?

    struct Content: Equatable {
        var source: UUID
        var origin, axisX, axisY, frame, offset: SIMD2<Float>
        var whiteBalance: simd_float3x3
        var isLinear: Bool
    }
    public init() {}
}

/// Runs the edit pipeline. The preview and the export both use `encode`.
public final class Renderer: @unchecked Sendable {
    public let device: MTLDevice
    let queue: MTLCommandQueue
    private let shrink, resample, develop: MTLComputePipelineState
    let clearMask, paintDabs, showStroke, finishStroke: MTLComputePipelineState
    private let noMasks: MTLTexture
    private let noGrain: MTLBuffer

    private static let margin = 3
    private static let maskStride = 16

    private struct Params {
        var toOutput, cameraMatrix, whiteBalance, calibration: simd_float3x3
        var toProPhoto, fromProPhoto, toLMS, fromLMS, toSRGB: simd_float3x3
        var outputLuma: SIMD4<Float>
        var sharpenWeights: (SIMD4<Float>, SIMD4<Float>)
        var paper: SIMD4<Float>
        var origin, axisX, axisY, frame, offset, grainScale, chromaNeed, lightWeight, range: SIMD2<Float>
        var airlight, pixelScale, sharpening, sharpenMasking, noiseReduction, texture, shadowTint, skinHue: Float
        var grain, grainCell, vignette: Float
        var hasCamera, hasCameraTable, hasChroma, hasCalibration, hasMixer, hasCurves, wheelCount, maskCount: UInt32
        var overlay: Int32
    }

    private let toProPhoto, fromProPhoto, toLMS, fromLMS: simd_float3x3
    private let skinHue = look_skin_hue()
    private let grainTiles = GrainTiles()

    public init() throws {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
            throw RenderError.noGPU
        }
        self.device = device
        var a = [Float](repeating: 0, count: 9), b = a, c = a, d = a
        look_matrices(&a, &b, &c, &d)
        toProPhoto = simd_float3x3(values: a)
        fromProPhoto = simd_float3x3(values: b)
        toLMS = simd_float3x3(values: c)
        fromLMS = simd_float3x3(values: d)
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
        guard let noMasks = device.makeTexture(descriptor: empty),
              let noGrain = device.makeBuffer(length: 16, options: .storageModeShared) else { throw RenderError.noGPU }
        self.noGrain = noGrain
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

    /// Measures the photo. Needed once after each decode.
    /// - Parameters:
    ///   - camera: The JPEG that the camera made of the same photo, to match its colours.
    ///   - look: The look from an earlier decode of the same photo, so that preview and export are equal.
    ///   - scale: Pixels of `source` for each pixel of the sensor, along an edge.
    public func prepare(_ source: MTLTexture, camera: CGImage? = nil, look: CameraLook? = nil,
                        scale: Double = 1) throws -> PreparedImage {
        let shrinking = min(1, 768 / Double(max(source.width, source.height)))
        let w = max(1, Int((Double(source.width) * shrinking).rounded()))
        let h = max(1, Int((Double(source.height) * shrinking).rounded()))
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
        return try PreparedImage(texture: source, small: pixels, width: w, height: h,
                                 look: look ?? CameraLook(pixels: pixels, width: w, height: h, camera: camera), scale: scale)
    }

    /// Makes the slow parts of an edit ahead, so that the first picture shows without a wait.
    public func warm(_ image: PreparedImage, settings: EditSettings) throws {
        _ = try image.maps(for: settings)
        let values = settings.values
        if values[.grain] > 0 {
            _ = try grainTiles.tile(GrainTiles.Key(size: values[.grainSize], roughness: 50 + values[.grainRoughness]),
                                    device: device, onRefined: nil)
        }
    }

    /// Draws part of the edited photo into `output`.
    /// - Parameters:
    ///   - frame: Size of the whole cropped photo in output pixels.
    ///   - offset: Position of `output` within that frame. Pixels outside the photo turn black,
    ///     or white on the paper of a white square.
    ///   - masks: Textures from a `MaskPainter` that has drawn `settings.masks`.
    ///   - overlay: Index of a mask to show in red.
    ///   - onRefined: For a live view. Slow parts then come from the last edit, and this is called on another thread
    ///     when the right ones are ready, so that the view can draw again.
    public func encode(_ image: PreparedImage, to output: MTLTexture, settings: EditSettings, space: OutputSpace,
                       frame: SIMD2<Float>, offset: SIMD2<Float> = .zero, masks: MTLTexture? = nil,
                       overlay: Int? = nil, scratch: RenderScratch, onRefined: (@Sendable () -> Void)? = nil,
                       in buffer: MTLCommandBuffer) throws {
        let margin = Self.margin
        let w = output.width + 2 * margin, h = output.height + 2 * margin
        if scratch.tile?.width != w || scratch.tile?.height != h {
            scratch.tile = nil
            scratch.content = nil
            scratch.tile = try makeTexture(.rgba16Float, w, h, storage: .private)
        }
        let values = settings.values
        func amount(_ parameter: Parameter) -> Float { Float(values[parameter] / 100) }
        func shaderValue(_ parameter: Parameter, in values: ParameterValues) -> Float {
            Float(parameter == .exposure ? values[parameter] : values[parameter] / 100)
        }
        let size = (width: Double(image.texture.width), height: Double(image.texture.height))
        func corner(_ x: Double, _ y: Double) -> SIMD2<Float> {
            let p = settings.geometry.sourcePoint(Point(x, y), width: size.width, height: size.height)
            return SIMD2(Float(p.x), Float(p.y))
        }
        let origin = corner(0, 0)
        let cropped = settings.geometry.croppedSize(width: size.width, height: size.height)

        // Contrast, whites, blacks and white balance of the whole photo are in the tables and matrices.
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

        let isLinear = settings.toneCurve == .linear
        let maps = try image.maps(for: settings, onRefined: onRefined), tables = try image.tables(for: settings), facts = tables.facts
        let camera = image.look.values
        let pixelScale = cropped.width / Double(max(frame.x, 1)), long = max(size.width, size.height)
        // The grain belongs to the photo, so it looks the same at every export size.
        let grainCell = Float(12000 * pixelScale / long)
        let grain = values[.grain] > 0 && grainCell < 500
            ? try grainTiles.tile(GrainTiles.Key(size: values[.grainSize], roughness: 50 + values[.grainRoughness]),
                                  device: device, onRefined: onRefined) : nil
        var weights = [Float](repeating: 0, count: 8), sharpenGain: Float = 0
        look_sharpening(Float(image.scale / pixelScale), &weights, &sharpenGain)
        var paper = SIMD4<Float>.zero
        if settings.geometry.aspect == .whiteSquare {
            // Less than half a pixel more, for bars that differ by one pixel. More would show as a line beside the photo.
            let reach = frame.max() / 2 + 0.25
            paper = SIMD4(lowHalf: frame / 2 - reach, highHalf: frame / 2 + reach)
        }
        func flag(_ value: Int32) -> UInt32 { value != 0 ? 1 : 0 }

        var params = Params(
            toOutput: space.fromRec2020,
            cameraMatrix: isLinear ? matrix_identity_float3x3 : simd_float3x3(tuple: camera.matrix),
            whiteBalance: maps.whiteBalance, calibration: simd_float3x3(tuple: facts.calibration),
            toProPhoto: toProPhoto, fromProPhoto: fromProPhoto, toLMS: toLMS, fromLMS: fromLMS,
            toSRGB: OutputSpace.sRGB.fromRec2020, outputLuma: SIMD4(ColorMath.luma(space.toXYZ), 0),
            sharpenWeights: (SIMD4(weights[0..<4]), SIMD4(weights[4..<8])), paper: paper,
            origin: origin, axisX: corner(1, 0) - origin, axisY: corner(0, 1) - origin, frame: frame, offset: offset,
            grainScale: SIMD2(Float(size.width / long), Float(size.height / long)) * 12000,
            chromaNeed: SIMD2(facts.chroma_need.0, facts.chroma_need.1),
            lightWeight: SIMD2(facts.light_weight.0, facts.light_weight.1), range: SIMD2(maps.range.low, maps.range.high),
            airlight: maps.range.airlight, pixelScale: Float(pixelScale),
            sharpening: Float(values[.sharpening] / 150) * sharpenGain, sharpenMasking: amount(.sharpeningMask),
            noiseReduction: amount(.noiseReduction),
            // Smoothing acts weaker than sharpening of the same amount.
            texture: amount(.texture) * (values[.texture] < 0 ? 0.67 : 1),
            shadowTint: amount(.calibrationShadowTint), skinHue: skinHue,
            grain: grain != nil ? look_grain_strength(Float(values[.grain]), Float(values[.grainSize]), Float(50 + values[.grainRoughness])) : 0,
            grainCell: grainCell, vignette: amount(.vignette),
            hasCamera: isLinear ? 0 : 1, hasCameraTable: isLinear ? 0 : flag(camera.has_table), hasChroma: flag(facts.has_chroma),
            hasCalibration: flag(facts.has_calibration), hasMixer: flag(facts.has_mixer), hasCurves: flag(facts.has_curves),
            wheelCount: UInt32(facts.wheel_count), maskCount: UInt32(used.count),
            overlay: Int32(overlay.flatMap { $0 < used.count ? $0 : nil } ?? -1))

        guard let tile = scratch.tile, let encoder = buffer.makeComputeCommandEncoder() else {
            throw RenderError.failed("No command buffer.")
        }
        encoder.setBytes(&params, length: MemoryLayout<Params>.stride, index: 0)
        let content = RenderScratch.Content(source: image.id, origin: origin, axisX: params.axisX, axisY: params.axisY,
                                            frame: frame, offset: offset, whiteBalance: maps.whiteBalance, isLinear: isLinear)
        if scratch.content != content {
            encoder.setTexture(image.texture, index: 0)
            encoder.setTexture(tile, index: 1)
            encoder.setBuffer(image.cameraTable, offset: 0, index: 1)
            dispatch(encoder, resample, w, h)
            scratch.content = content
        }

        encoder.setTexture(tile, index: 0)
        encoder.setTexture(output, index: 1)
        encoder.setTexture(maps.tone, index: 2)
        encoder.setTexture(maps.detail, index: 3)
        encoder.setTexture(masks ?? noMasks, index: 4)
        encoder.setBytes(&global, length: global.count * 4, index: 1)
        encoder.setBytes(&local, length: local.count * 4, index: 2)
        encoder.setBuffer(tables.buffer, offset: 0, index: 3)
        encoder.setBuffer(grain?.0 ?? noGrain, offset: 0, index: 4)
        encoder.setBuffer(grain?.1 ?? noGrain, offset: 0, index: 5)
        dispatch(encoder, develop, output.width, output.height)
        encoder.endEncoding()
    }

    /// Renders the picture at `width` by `height`, a strip of rows at a time, so only the
    /// 8-bit result is held whole. Without a size, one output pixel is one source pixel.
    public func renderImage(_ image: PreparedImage, settings: EditSettings, space: OutputSpace,
                            size: (width: Int, height: Int)? = nil) throws -> CGImage {
        let natural = settings.geometry.pictureSize(width: Double(image.texture.width), height: Double(image.texture.height))
        let width = size?.width ?? max(1, Int(natural.width.rounded()))
        let height = size?.height ?? max(1, Int(natural.height.rounded()))
        // On a white square, the photo takes a part of the picture, at whole pixels.
        let cropped = settings.geometry.croppedSize(width: Double(image.texture.width), height: Double(image.texture.height))
        let scale = Double(width) / natural.width, isSquare = settings.geometry.aspect == .whiteSquare
        let photoWidth = isSquare ? max(1, Int((cropped.width * scale).rounded())) : width
        let photoHeight = isSquare ? max(1, Int((cropped.height * scale).rounded())) : height
        let left = (width - photoWidth) / 2, top = (height - photoHeight) / 2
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
                       frame: SIMD2(Float(photoWidth), Float(photoHeight)), offset: SIMD2(Float(-left), Float(y - top)),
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
