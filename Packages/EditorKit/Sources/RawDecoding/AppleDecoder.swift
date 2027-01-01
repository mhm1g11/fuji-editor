import CoreImage
import Foundation
import Metal

/// The default decoder, a thin layer over CIRAWFilter asked for scene-linear output.
public struct AppleDecoder: RawDecoder {
    public let kind = DecoderKind.apple
    public init() {}

    public func decode(_ url: URL, size: DecodeSize, device: MTLDevice) throws -> LinearImage {
        guard let filter = CIRAWFilter(imageURL: url), filter.nativeSize.width > 0 else {
            throw RawError.cannotOpen
        }
        // Boost is Apple's tone curve. At zero the output is proportional to the scene.
        filter.boostAmount = 0
        filter.isGamutMappingEnabled = false
        filter.extendedDynamicRangeAmount = 1
        if case .preview(let edge) = size {
            let longest = max(filter.nativeSize.width, filter.nativeSize.height)
            filter.scaleFactor = Float(min(1, CGFloat(edge) / longest))
        }
        guard let image = filter.outputImage, !image.extent.isEmpty, !image.extent.isInfinite else {
            throw RawError.cannotOpen
        }

        let extent = image.extent.integral
        let texture = try makeTexture(device, format: .rgba16Float, width: Int(extent.width),
                                      height: Int(extent.height),
                                      usage: [.shaderRead, .shaderWrite, .renderTarget])
        let space = CGColorSpace(name: CGColorSpace.extendedLinearITUR_2020)!
        let context = CIContext(mtlDevice: device, options: [
            .workingColorSpace: space,
            .workingFormat: CIFormat.RGBAh,
            .cacheIntermediates: false,
        ])
        // Core Image counts rows from the bottom, Metal from the top.
        let upright = image
            .transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
            .transformed(by: CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: extent.height))
        let destination = CIRenderDestination(mtlTexture: texture, commandBuffer: nil)
        destination.colorSpace = space
        _ = try context.startTask(toRender: upright, to: destination).waitUntilCompleted()

        // CIRAWFilter can return an empty image for a camera mode it does not support.
        guard !isBlank(texture) else { throw RawError.blank }
        return LinearImage(texture: texture, decoder: .apple,
                           version: "Apple RAW \(filter.decoderVersion.rawValue)", warnings: [],
                           scale: Double(filter.scaleFactor), cameraJPEG: cameraJPEG(in: url))
    }

    private func isBlank(_ texture: MTLTexture) -> Bool {
        let side = min(64, texture.width, texture.height)
        var pixels = [UInt16](repeating: 0, count: side * side * 4)
        texture.getBytes(&pixels, bytesPerRow: side * 8,
                         from: MTLRegionMake2D((texture.width - side) / 2, (texture.height - side) / 2, side, side),
                         mipmapLevel: 0)
        // Alpha is zero everywhere when nothing was drawn.
        return stride(from: 3, to: pixels.count, by: 4).allSatisfy { pixels[$0] == 0 }
    }
}
