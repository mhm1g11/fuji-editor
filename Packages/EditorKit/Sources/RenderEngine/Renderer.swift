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

/// Runs the edit pipeline. The preview and the export both use `encode`.
public final class Renderer: @unchecked Sendable {
    public let device: MTLDevice
    private let queue: MTLCommandQueue
    private let pipeline: MTLComputePipelineState

    private struct Params {
        var adjust: simd_float3x3
        var toOutput: simd_float3x3
        var offset: SIMD2<UInt32>
        var scale: SIMD2<Float>
        var cameraTone: UInt32
    }

    public init() throws {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
            throw RenderError.noGPU
        }
        self.device = device
        self.queue = queue
        let library = try device.makeLibrary(source: shaderSource, options: nil)
        guard let function = library.makeFunction(name: "develop") else { throw RenderError.failed("Missing shader.") }
        pipeline = try device.makeComputePipelineState(function: function)
    }

    public func makeCommandBuffer() -> MTLCommandBuffer? { queue.makeCommandBuffer() }

    /// Fills `output` with the part of `source` that starts at `offset`.
    public func encode(_ source: MTLTexture, to output: MTLTexture, settings: EditSettings, space: OutputSpace,
                       offset: SIMD2<UInt32> = .zero, scale: SIMD2<Float> = .one, in buffer: MTLCommandBuffer) {
        guard let encoder = buffer.makeComputeCommandEncoder() else { return }
        var params = Params(adjust: ColorMath.adjustment(settings), toOutput: space.fromRec2020,
                            offset: offset, scale: scale, cameraTone: settings.toneCurve == .camera ? 1 : 0)
        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(source, index: 0)
        encoder.setTexture(output, index: 1)
        encoder.setBytes(&params, length: MemoryLayout<Params>.stride, index: 0)
        let w = pipeline.threadExecutionWidth
        encoder.dispatchThreadgroups(
            MTLSize(width: (output.width + w - 1) / w, height: (output.height + 7) / 8, depth: 1),
            threadsPerThreadgroup: MTLSize(width: w, height: 8, depth: 1))
        encoder.endEncoding()
    }

    /// Full-size render, a strip of rows at a time, so only the 8-bit result is held whole.
    public func renderImage(_ source: MTLTexture, settings: EditSettings, space: OutputSpace) throws -> CGImage {
        let width = source.width, height = source.height, rows = 512
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm, width: width, height: min(rows, height), mipmapped: false)
        descriptor.usage = [.shaderWrite]
        descriptor.storageMode = .shared
        guard let strip = device.makeTexture(descriptor: descriptor),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                      space: space.cgColorSpace, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
              let base = context.data else { throw RenderError.failed("Not enough memory.") }

        for y in stride(from: 0, to: height, by: rows) {
            guard let buffer = queue.makeCommandBuffer() else { throw RenderError.failed("No command buffer.") }
            encode(source, to: strip, settings: settings, space: space, offset: SIMD2(0, UInt32(y)), in: buffer)
            buffer.commit()
            buffer.waitUntilCompleted()
            if let error = buffer.error { throw RenderError.failed(error.localizedDescription) }
            strip.getBytes(base + y * width * 4, bytesPerRow: width * 4,
                           from: MTLRegionMake2D(0, 0, width, min(rows, height - y)), mipmapLevel: 0)
        }
        guard let image = context.makeImage() else { throw RenderError.failed("No image.") }
        return image
    }
}
