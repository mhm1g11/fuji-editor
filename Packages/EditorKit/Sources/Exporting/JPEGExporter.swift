import EditModel
import Foundation
import ImageIO
import Metal
import RenderEngine
import UniformTypeIdentifiers

public enum ExportError: LocalizedError {
    case writeFailed
    public var errorDescription: String? { "The JPEG could not be written." }
}

public enum JPEGExporter {
    /// Writes a full-size sRGB JPEG with the camera's metadata.
    public static func export(_ source: MTLTexture, settings: EditSettings, metadataFrom raw: URL,
                              quality: Double, renderer: Renderer, to url: URL) throws {
        let image = try renderer.renderImage(source, settings: settings, space: .sRGB)
        guard let destination = CGImageDestinationCreateWithURL(
            url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else { throw ExportError.writeFailed }
        var properties = metadata(of: raw)
        properties[kCGImageDestinationLossyCompressionQuality] = quality
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw ExportError.writeFailed }
    }

    static func metadata(of raw: URL) -> [CFString: Any] {
        guard let source = CGImageSourceCreateWithURL(raw as CFURL, nil),
              let all = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else { return [:] }
        var kept: [CFString: Any] = [:]
        for key in [kCGImagePropertyExifDictionary, kCGImagePropertyExifAuxDictionary,
                    kCGImagePropertyGPSDictionary, kCGImagePropertyTIFFDictionary] {
            kept[key] = all[key]
        }
        // The pixels are already upright, and their size and colour space are the export's own.
        kept[kCGImagePropertyOrientation] = 1
        if var tiff = kept[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
            tiff[kCGImagePropertyTIFFOrientation] = 1
            kept[kCGImagePropertyTIFFDictionary] = tiff
        }
        if var exif = kept[kCGImagePropertyExifDictionary] as? [CFString: Any] {
            exif[kCGImagePropertyExifPixelXDimension] = nil
            exif[kCGImagePropertyExifPixelYDimension] = nil
            exif[kCGImagePropertyExifColorSpace] = nil
            kept[kCGImagePropertyExifDictionary] = exif
        }
        return kept
    }
}
