import CoreGraphics
import Foundation
import ImageIO
import Metal
import simd
import XCTest
@testable import RawDecoding

/// Compares the linear decode of one RAF with finished JPEGs of it, patch by patch, for matching a look.
/// REFERENCE_RAF is the file. REFERENCE_JPEGS lists the JPEGs, separated by "|". They must not be cropped.
/// Prints linear Rec.2020 times 10,000: the decode, then each JPEG.
final class ReferenceTests: XCTestCase {
    func testPrintPatches() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let raf = environment["REFERENCE_RAF"], let list = environment["REFERENCE_JPEGS"] else {
            throw XCTSkip("Set REFERENCE_RAF and REFERENCE_JPEGS.")
        }
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let texture = try AppleDecoder().decode(URL(fileURLWithPath: raf), size: .preview(3072), device: device).texture
        let long = 1536, side = 8
        let scale = Double(long) / Double(max(texture.width, texture.height))
        let w = Int((Double(texture.width) * scale).rounded()), h = Int((Double(texture.height) * scale).rounded())

        var images = [shrink(texture, w, h)]
        for path in list.split(separator: "|") {
            let url = URL(fileURLWithPath: String(path))
            let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil), "\(path)")
            let image = try XCTUnwrap(CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 20000,
            ] as CFDictionary))
            print("REF \(url.lastPathComponent) \(image.width)x\(image.height)", (image.colorSpace?.name as String?) ?? "no name")
            XCTAssertEqual(Double(image.width) / Double(image.height), Double(w) / Double(h), accuracy: 0.01, "cropped")
            images.append(try linear(image, w, h))
        }

        struct Patch { var colors: [SIMD3<Float>]; var spread: Float }
        var patches: [Patch] = []
        for y in stride(from: side, to: h - 2 * side, by: side) {
            for x in stride(from: side, to: w - 2 * side, by: side) {
                var colors: [SIMD3<Float>] = [], spread: Float = 0
                for image in images {
                    var sum = SIMD3<Float>(), low = Float.infinity, high: Float = 0
                    for j in 0..<side {
                        for i in 0..<side {
                            let c = image[(y + j) * w + x + i]
                            sum += c
                            low = min(low, max(c.y, 0.001))
                            high = max(high, max(c.y, 0.001))
                        }
                    }
                    colors.append(sum / Float(side * side))
                    spread = max(spread, log2(high / low))
                }
                patches.append(Patch(colors: colors, spread: spread))
            }
        }
        // The smoothest patches, and not too many of one colour.
        var taken: [SIMD3<Int32>: Int] = [:]
        var lines = 0
        for patch in patches.sorted(by: { $0.spread < $1.spread }) where patch.spread < 1.5 && lines < 650 {
            let c = simd_max(patch.colors[0], .init(repeating: 0.0005))
            let bin = SIMD3<Int32>(Int32((log2(c.y) * 2).rounded()), Int32((log2(c.x / c.y) * 8).rounded()),
                                   Int32((log2(c.z / c.y) * 8).rounded()))
            guard taken[bin, default: 0] < 4 else { continue }
            taken[bin, default: 0] += 1
            lines += 1
            let text = patch.colors.map { c in (0..<3).map { String(Int((c[$0] * 10000).rounded())) }.joined(separator: " ") }
            print("P", text.joined(separator: " "))
        }
    }

    private func shrink(_ texture: MTLTexture, _ w: Int, _ h: Int) -> [SIMD3<Float>] {
        var source = [SIMD4<Float16>](repeating: .zero, count: texture.width * texture.height)
        texture.getBytes(&source, bytesPerRow: texture.width * 8,
                         from: MTLRegionMake2D(0, 0, texture.width, texture.height), mipmapLevel: 0)
        var result = [SIMD3<Float>](repeating: .zero, count: w * h)
        for y in 0..<h {
            let rows = y * texture.height / h..<max(y * texture.height / h + 1, (y + 1) * texture.height / h)
            for x in 0..<w {
                let columns = x * texture.width / w..<max(x * texture.width / w + 1, (x + 1) * texture.width / w)
                var sum = SIMD3<Float>()
                for j in rows {
                    for i in columns {
                        let p = source[j * texture.width + i]
                        sum += SIMD3(Float(p.x), Float(p.y), Float(p.z))
                    }
                }
                result[y * w + x] = sum / Float(rows.count * columns.count)
            }
        }
        return result
    }

    private func linear(_ image: CGImage, _ w: Int, _ h: Int) throws -> [SIMD3<Float>] {
        let info = CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.floatComponents.rawValue
            | CGBitmapInfo.byteOrder32Little.rawValue
        let context = try XCTUnwrap(CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 32, bytesPerRow: w * 16,
            space: CGColorSpace(name: CGColorSpace.extendedLinearITUR_2020)!, bitmapInfo: info))
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        let p = try XCTUnwrap(context.data).assumingMemoryBound(to: Float.self)
        return (0..<w * h).map { SIMD3(p[$0 * 4], p[$0 * 4 + 1], p[$0 * 4 + 2]) }
    }
}
