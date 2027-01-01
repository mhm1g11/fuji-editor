import EditModel
import Foundation
import ImageIO
import RenderEngine
import UniformTypeIdentifiers

public enum ExportError: LocalizedError {
    case writeFailed
    public var errorDescription: String? { "The JPEG could not be written." }
}

public enum ExportSize: String, CaseIterable, Codable, Sendable, Identifiable {
    case full, large, instagram
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .full: "Full size"
        case .large: "2048 px"
        case .instagram: "1080 px wide"
        }
    }

    /// Output pixels for a picture of this size in source pixels.
    public func pixels(width: Double, height: Double) -> (width: Int, height: Int) {
        let scale: Double
        switch self {
        case .full: scale = 1
        case .large: scale = 2048 / max(width, height)
        case .instagram: scale = 1080 / width
        }
        let w = max(1, Int((width * scale).rounded()))
        // Taken from the rounded width, so that a square stays a square.
        return (w, max(1, Int((Double(w) * height / width).rounded())))
    }
}

public struct ExportOptions: Codable, Equatable, Sendable {
    public var size = ExportSize.full
    /// 0 to 1.
    public var quality = 0.92
    public var keepsLocation = true
    public init() {}
}

public enum JPEGExporter {
    /// Writes an sRGB JPEG of the finished picture with the camera's metadata.
    public static func export(_ image: PreparedImage, settings: EditSettings, options: ExportOptions,
                              metadataFrom raw: URL, renderer: Renderer, to url: URL) throws {
        let picture = settings.geometry.pictureSize(width: Double(image.texture.width), height: Double(image.texture.height))
        let size = options.size.pixels(width: picture.width, height: picture.height)
        let result = try renderer.renderImage(image, settings: settings, space: .sRGB, size: size)
        guard let destination = CGImageDestinationCreateWithURL(
            url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else { throw ExportError.writeFailed }
        var properties = metadata(of: raw)
        if !options.keepsLocation { properties[kCGImagePropertyGPSDictionary] = nil }
        properties[kCGImageDestinationLossyCompressionQuality] = options.quality
        CGImageDestinationAddImage(destination, result, properties as CFDictionary)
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
