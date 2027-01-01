import CoreGraphics
import Foundation
import ImageIO
import Metal

public enum DecoderKind: String, Codable, CaseIterable, Sendable, Identifiable {
    case apple, libRaw
    public var id: String { rawValue }
    public var title: String { self == .apple ? "Apple" : "LibRaw" }
}

public enum DecodeSize: Sendable, Equatable {
    /// Longest edge in pixels, at most.
    case preview(Int)
    case full
}

/// A developed photo in linear extended Rec.2020, 16-bit float, with no tone curve.
public struct LinearImage: @unchecked Sendable {
    public let texture: MTLTexture
    public let decoder: DecoderKind
    /// Decoder and version, saved with every edit so that a photo reopens the same way.
    public let version: String
    /// Problems the user should know about, such as missing colour data.
    public let warnings: [String]
    /// Pixels of the texture for each pixel of the sensor, along an edge.
    public let scale: Double
    /// The JPEG that the camera made of the same photo and put into the RAF.
    public let cameraJPEG: CGImage?
}

/// Reads the JPEG in a RAF, the right way up.
func cameraJPEG(in url: URL) -> CGImage? {
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
    return CGImageSourceCreateThumbnailAtIndex(source, 0, [
        kCGImageSourceCreateThumbnailFromImageIfAbsent: false,
        kCGImageSourceCreateThumbnailWithTransform: true,
    ] as CFDictionary)
}

public protocol RawDecoder: Sendable {
    var kind: DecoderKind { get }
    func decode(_ url: URL, size: DecodeSize, device: MTLDevice) throws -> LinearImage
}

public enum RawError: LocalizedError {
    case cannotOpen
    case blank
    case outOfMemory
    case libRaw(String)

    public var errorDescription: String? {
        switch self {
        case .cannotOpen: "This file could not be opened as a RAW photo."
        case .blank: "The decoder recognised the camera but returned an empty image."
        case .outOfMemory: "There was not enough memory to open this photo."
        case .libRaw(let message): "LibRaw could not open this file. \(message)"
        }
    }
}

func makeTexture(_ device: MTLDevice, format: MTLPixelFormat, width: Int, height: Int,
                 usage: MTLTextureUsage) throws -> MTLTexture {
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(
        pixelFormat: format, width: width, height: height, mipmapped: false)
    descriptor.usage = usage
    descriptor.storageMode = .shared
    guard let texture = device.makeTexture(descriptor: descriptor) else { throw RawError.outOfMemory }
    return texture
}
