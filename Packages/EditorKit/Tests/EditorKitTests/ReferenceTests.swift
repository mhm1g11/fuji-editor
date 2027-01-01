import CoreGraphics
import EditModel
import Foundation
import ImageIO
import Metal
import simd
import XCTest
@testable import Exporting
@testable import Presets
@testable import RawDecoding
@testable import RenderEngine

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

    /// Compares this app's own JPEGs with the ones of LightCraft. REFERENCE_PRESETS is a preset file of LightCraft.
    /// Each JPEG in REFERENCE_JPEGS can name its preset in front, as in "Name=/path/to.jpg". Without a name, it has no preset.
    /// Writes this app's JPEGs to REFERENCE_OUTPUT.
    func testCompareWithLightCraft() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let raf = environment["REFERENCE_RAF"], let list = environment["REFERENCE_JPEGS"],
              let file = environment["REFERENCE_PRESETS"], let folder = environment["REFERENCE_OUTPUT"] else {
            throw XCTSkip("Set REFERENCE_RAF, REFERENCE_JPEGS, REFERENCE_PRESETS and REFERENCE_OUTPUT.")
        }
        let presets = try LightCraftImporter.read(Data(contentsOf: URL(fileURLWithPath: file)), fileName: file).presets
        let output = URL(fileURLWithPath: folder), raw = URL(fileURLWithPath: raf)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let renderer = try Renderer()
        let decoded = try AppleDecoder().decode(raw, size: .full, device: renderer.device)
        let photo = try renderer.prepare(decoded.texture, camera: decoded.cameraJPEG, scale: decoded.scale)
        print("LC look fitted \(photo.look.isFitted)")
        for entry in list.split(separator: "|") {
            let parts = entry.split(separator: "=", maxSplits: 1).map(String.init)
            let name = parts.count > 1 ? parts[0] : "No preset"
            var settings = EditSettings()
            if parts.count > 1 { settings = try XCTUnwrap(presets.first { $0.name == name }, name).applied(to: settings) }
            let url = output.appendingPathComponent("\(name).jpg")
            try JPEGExporter.export(photo, settings: settings, options: ExportOptions(), metadataFrom: raw, renderer: renderer, to: url)
            let ours = try encoded(url), theirs = try encoded(URL(fileURLWithPath: parts[parts.count - 1]))
            XCTAssertEqual([ours.width, ours.height], [theirs.width, theirs.height], name)
            guard ours.pixels.count == theirs.pixels.count else { continue }
            report(name, ours.pixels, theirs.pixels)
        }
    }

    /// Small, so that grain and tiny shifts do not count.
    private func encoded(_ url: URL) throws -> (pixels: [SIMD3<Float>], width: Int, height: Int) {
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil), url.path)
        let image = try XCTUnwrap(CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 384,
        ] as CFDictionary))
        let w = image.width, h = image.height
        let context = try XCTUnwrap(CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        let p = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        return ((0..<w * h).map { SIMD3(Float(p[$0 * 4]), Float(p[$0 * 4 + 1]), Float(p[$0 * 4 + 2])) }, w, h)
    }

    /// Differences in levels of 255. First of all pixels, then by brightness and by hue of LightCraft's pixel.
    private func report(_ name: String, _ ours: [SIMD3<Float>], _ theirs: [SIMD3<Float>]) {
        func line(_ label: String, _ places: [Int]) {
            guard !places.isEmpty else { return }
            var signed = SIMD3<Float>(), size: [Float] = [], colour: SIMD2<Float> = .zero
            for i in places {
                let d = ours[i] - theirs[i]
                signed += d
                size.append((abs(d.x) + abs(d.y) + abs(d.z)) / 3)
                colour += SIMD2(ours[i].max() - ours[i].min(), theirs[i].max() - theirs[i].min())
            }
            size.sort()
            let n = Float(places.count), mean = signed / n
            print(String(format: "LC %@ %@ n %d mean %.2f p50 %.2f p95 %.2f signed %.2f %.2f %.2f colour %.1f %.1f", name, label,
                         places.count, size.reduce(0, +) / n, size[size.count / 2], size[size.count * 95 / 100],
                         mean.x, mean.y, mean.z, colour.x / n, colour.y / n))
        }
        let all = Array(ours.indices)
        line("all", all)
        for (k, places) in Dictionary(grouping: all, by: { Int((theirs[$0] * SIMD3(0.2126, 0.7152, 0.0722)).sum() / 32) })
            .sorted(by: { $0.key < $1.key }) { line("brightness \(k * 32)", places) }
        let colours = Dictionary(grouping: all) { i -> Int in
            let c = theirs[i], d = c.max() - c.min()
            guard d > 25 else { return -1 }
            let h = c.max() == c.x ? (c.y - c.z) / d : c.max() == c.y ? (c.z - c.x) / d + 2 : (c.x - c.y) / d + 4
            return (Int((h * 2).rounded()) + 12) % 12
        }
        for (k, places) in colours.sorted(by: { $0.key < $1.key }) { line(k < 0 ? "grey" : "hue \(k * 30)", places) }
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
