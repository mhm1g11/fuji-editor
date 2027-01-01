import CLibRaw
import CoreGraphics
import Foundation
import ImageIO
import Metal
import simd
import XCTest
@testable import RawDecoding
@testable import RenderEngine

/// Prints how linear light maps to the camera's own JPEG, for fitting the base tone curve.
/// Needs RAF_SAMPLES, like SampleTests.
final class ToneTests: XCTestCase {
    func testPrintCameraTone() throws {
        guard let folder = ProcessInfo.processInfo.environment["RAF_SAMPLES"] else {
            throw XCTSkip("Set RAF_SAMPLES to a folder of RAF files.")
        }
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let files = try FileManager.default
            .contentsOfDirectory(at: URL(fileURLWithPath: folder), includingPropertiesForKeys: nil)
            .filter { $0.pathExtension.lowercased() == "raf" }
        for file in files {
            var info = fuji_raw_info()
            var pixels: UnsafeMutablePointer<UInt16>?
            XCTAssertEqual(file.withUnsafeFileSystemRepresentation { fuji_raw_develop($0, 0, &pixels, &info) }, 0)
            fuji_raw_free(pixels)
            print("TONE \(file.lastPathComponent) DR \(info.dynamic_range) brightness \(info.brightness_ev)",
                  "midpoint \(info.midpoint_shift) film \(info.film_mode)")
            let camera = try cameraSamples(file)
            row("camera", camera)
            for decoder in [AppleDecoder(), LibRawDecoder()] as [any RawDecoder] {
                row(decoder.kind.rawValue, samples(try decoder.decode(file, size: .preview(2560), device: device).texture))
            }
        }
    }

    private let steps: [Double] = [0.1, 1, 2, 5, 10, 15, 20, 25, 30, 35, 40, 45, 50, 55, 60, 65, 70, 75, 80, 85, 90,
                                   95, 98, 99, 99.9]

    /// Percentiles of luminance, then of red, green and blue, all in linear Rec.2020.
    private func row(_ name: String, _ colors: [SIMD3<Float>]) {
        let luma = SIMD3<Float>(0.2627, 0.6780, 0.0593)
        let channels: [(String, (SIMD3<Float>) -> Float)] = [
            ("Y", { ($0 * luma).sum() }), ("R", { $0.x }), ("G", { $0.y }), ("B", { $0.z }),
        ]
        for (label, value) in channels {
            let sorted = colors.map(value).sorted()
            let text = steps.map { String(format: "%.5f", sorted[min(sorted.count - 1, Int($0 / 100 * Double(sorted.count)))]) }
            print("TONE  \(name) \(label) \(text.joined(separator: " "))")
        }
    }

    private func samples(_ texture: MTLTexture) -> [SIMD3<Float>] {
        let w = texture.width, step = 4, half = texture.pixelFormat == .rgba16Float
        var line = [UInt16](repeating: 0, count: w * 4), result: [SIMD3<Float>] = []
        for y in stride(from: 0, to: texture.height, by: step) {
            texture.getBytes(&line, bytesPerRow: w * 8, from: MTLRegionMake2D(0, y, w, 1), mipmapLevel: 0)
            for x in stride(from: 0, to: w, by: step) {
                let p = (0..<3).map { half ? Float(Float16(bitPattern: line[x * 4 + $0])) : Float(line[x * 4 + $0]) / 65535 }
                result.append(SIMD3(p[0], p[1], p[2]))
            }
        }
        return result
    }

    private func cameraSamples(_ file: URL) throws -> [SIMD3<Float>] {
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(file as CFURL, nil))
        let image = try XCTUnwrap(CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageIfAbsent: false,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ] as CFDictionary))
        let space = (image.colorSpace?.name as String?) ?? "no name"
        print("TONE  camera JPEG \(image.width)x\(image.height) \(space)")
        let w = image.width, h = image.height
        let context = try XCTUnwrap(CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        let bytes = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        let toRec2020 = ColorMath.rec2020ToXYZ.inverse * ColorMath.sRGBToXYZ
        let linear = (0..<256).map { v -> Float in
            let x = Float(v) / 255
            return x <= 0.04045 ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4)
        }
        let step = max(1, w * h / 300_000)
        return stride(from: 0, to: w * h, by: step).map {
            let p = bytes + $0 * 4
            return toRec2020 * SIMD3(linear[Int(p[0])], linear[Int(p[1])], linear[Int(p[2])])
        }
    }
}
