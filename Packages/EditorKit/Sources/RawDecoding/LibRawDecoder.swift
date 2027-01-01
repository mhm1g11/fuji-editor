import CLibRaw
import Foundation
import Metal

/// The second decoder, for comparison and for files Apple rejects.
/// Slow at full size, because LibRaw's X-Trans code runs on one CPU core.
public struct LibRawDecoder: RawDecoder {
    public let kind = DecoderKind.libRaw
    /// Markesteijn passes for full-size images, 1 or 3.
    public var passes: Int32

    public init(passes: Int32 = 1) { self.passes = passes }

    public func decode(_ url: URL, size: DecodeSize, device: MTLDevice) throws -> LinearImage {
        var info = fuji_raw_info()
        var pixels: UnsafeMutablePointer<UInt16>?
        // The preview is half size whatever edge was asked for.
        let quality: Int32 = size == .full ? passes : 0
        let code = url.withUnsafeFileSystemRepresentation { fuji_raw_develop($0, quality, &pixels, &info) }
        guard code == 0, let pixels else { throw RawError.libRaw(String(cString: fuji_raw_error(code))) }
        defer { fuji_raw_free(pixels) }

        let texture = try makeTexture(device, format: .rgba16Unorm, width: Int(info.width),
                                      height: Int(info.height), usage: .shaderRead)
        texture.replace(region: MTLRegionMake2D(0, 0, Int(info.width), Int(info.height)), mipmapLevel: 0,
                        withBytes: pixels, bytesPerRow: Int(info.width) * 8)

        var warnings: [String] = []
        if info.has_color_matrix == 0 {
            warnings.append("LibRaw has no colour data for this camera, so colours are wrong.")
        }
        return LinearImage(texture: texture, decoder: .libRaw,
                           version: "LibRaw \(String(cString: fuji_raw_version()))", warnings: warnings,
                           scale: size == .full ? 1 : 0.5, cameraJPEG: cameraJPEG(in: url))
    }
}
