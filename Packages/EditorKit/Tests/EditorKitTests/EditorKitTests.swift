import EditModel
import Foundation
import ImageIO
import Metal
import XCTest
@testable import Exporting
@testable import RawDecoding
@testable import RenderEngine

final class RenderTests: XCTestCase {
    private func renderer() throws -> Renderer {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No GPU here.") }
        return try Renderer()
    }

    private func flat(_ value: Float16, _ renderer: Renderer, width: Int = 40, height: Int = 1100) throws -> MTLTexture {
        let texture = try makeTexture(renderer.device, format: .rgba16Float, width: width, height: height, usage: .shaderRead)
        let row = (0..<width * height).flatMap { _ in [value, value, value, Float16(1)] }
        row.withUnsafeBytes {
            texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0,
                            withBytes: $0.baseAddress!, bytesPerRow: width * 8)
        }
        return texture
    }

    private func pixel(_ image: CGImage, x: Int = 5, y: Int) -> [Int] {
        let data = image.dataProvider!.data! as Data
        let start = y * image.bytesPerRow + x * 4
        return (0..<3).map { Int(data[start + $0]) }
    }

    func testGreyStaysNeutralAndEncodesAsSRGB() throws {
        let r = try renderer()
        let image = try r.renderImage(flat(0.18, r), settings: EditSettings(toneCurve: .linear), space: .sRGB)
        // 0.18 linear is 118 in sRGB. Rows 5 and 1090 lie in different strips.
        for y in [5, 1090] { for c in pixel(image, y: y) { XCTAssertEqual(c, 118, accuracy: 1) } }
    }

    func testCameraToneIsNeutralAndRisesToWhite() throws {
        let r = try renderer()
        var last = -1
        for light: Float16 in [0, 0.02, 0.05, 0.1, 0.2, 0.4, 0.8, 1.5, 4] {
            let p = pixel(try r.renderImage(flat(light, r), settings: EditSettings(), space: .sRGB), y: 5)
            XCTAssertLessThanOrEqual(p.max()! - p.min()!, 1, "\(light)")
            XCTAssertGreaterThan(p[1], last, "\(light)")
            last = p[1]
        }
        XCTAssertEqual(last, 255)
        // At the middle of the curve, 0.2, the output is half of full light, which is 188 in sRGB.
        let middle = try r.renderImage(flat(0.2, r), settings: EditSettings(), space: .sRGB)
        XCTAssertEqual(pixel(middle, y: 5)[1], 188, accuracy: 1)
    }

    func testOneStopDoublesLinearLight() throws {
        let r = try renderer()
        let up = try r.renderImage(flat(0.18, r), settings: EditSettings(exposure: 1), space: .sRGB)
        let reference = try r.renderImage(flat(0.36, r), settings: EditSettings(), space: .sRGB)
        XCTAssertEqual(pixel(up, y: 5)[1], pixel(reference, y: 5)[1], accuracy: 1)
    }

    func testWarmerRaisesRedAndLowersBlue() throws {
        let r = try renderer()
        let p = pixel(try r.renderImage(flat(0.18, r), settings: EditSettings(temperature: 50), space: .sRGB), y: 5)
        XCTAssertGreaterThan(p[0], p[1])
        XCTAssertLessThan(p[2], p[1])
    }
}

/// Runs on every RAF in the folder named by RAF_SAMPLES. Skipped without one.
final class SampleTests: XCTestCase {
    func testSamplesDecodeAndExport() throws {
        guard let folder = ProcessInfo.processInfo.environment["RAF_SAMPLES"] else {
            throw XCTSkip("Set RAF_SAMPLES to a folder of RAF files.")
        }
        let files = try FileManager.default
            .contentsOfDirectory(at: URL(fileURLWithPath: folder), includingPropertiesForKeys: nil)
            .filter { $0.pathExtension.lowercased() == "raf" }
        XCTAssertFalse(files.isEmpty, "No RAF files in \(folder)")
        let output = ProcessInfo.processInfo.environment["RAF_OUTPUT"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.temporaryDirectory
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let renderer = try Renderer()
        for file in files {
            for decoder in [AppleDecoder(), LibRawDecoder()] as [any RawDecoder] {
                let start = Date()
                let image = try decoder.decode(file, size: .full, device: renderer.device)
                let seconds = Date().timeIntervalSince(start)
                XCTAssertGreaterThan(max(image.texture.width, image.texture.height), 4000, file.lastPathComponent)
                XCTAssertEqual(image.warnings, [], file.lastPathComponent)
                let out = output
                    .appendingPathComponent("\(file.deletingPathExtension().lastPathComponent)-\(decoder.kind.rawValue).jpg")
                try JPEGExporter.export(image.texture, settings: EditSettings(), metadataFrom: file, quality: 0.9,
                                        renderer: renderer, to: out)
                print("\(file.lastPathComponent) \(image.version) \(image.texture.width)x\(image.texture.height)",
                      String(format: "%.2f s", seconds))

                // The camera's own JPEG inside the RAF shows what the photo should look like.
                let ours = try grid(CGImageSourceCreateWithURL(out as CFURL, nil).flatMap {
                    CGImageSourceCreateImageAtIndex($0, 0, nil)
                }, "export")
                let camera = try grid(cameraJPEG(file), "camera JPEG")
                let upright = correlation(ours, camera), upsideDown = correlation(ours.reversed(), camera)
                let means = { (g: [SIMD3<Double>]) in g.reduce(.zero, +) / Double(g.count) }
                print("  match \(upright), upside down \(upsideDown), mean ours \(means(ours)), camera \(means(camera))")
                let difference = zip(ours, camera).map { a, b in (0..<3).map { abs(a[$0] - b[$0]) }.reduce(0, +) / 3 }
                let chroma = { (g: [SIMD3<Double>]) in g.map { $0.max() - $0.min() }.reduce(0, +) / Double(g.count) }
                print("  difference \(difference.reduce(0, +) / Double(difference.count)),",
                      "colour strength ours \(chroma(ours)), camera \(chroma(camera))")
                XCTAssertGreaterThan(upright, 0.85, "\(file.lastPathComponent) \(decoder.kind)")
                XCTAssertGreaterThan(upright, upsideDown, "\(file.lastPathComponent) \(decoder.kind)")
            }
        }
    }

    private func cameraJPEG(_ file: URL) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(file as CFURL, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageIfAbsent: false,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ] as CFDictionary)
    }

    /// Mean sRGB colours, 0 to 255, on a coarse grid, row by row from the top.
    private func grid(_ image: CGImage?, _ name: String) throws -> [SIMD3<Double>] {
        let image = try XCTUnwrap(image, "No \(name)")
        let w = 480, h = 320, block = 20
        let context = try XCTUnwrap(CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        let bytes = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        var cells = [SIMD3<Double>](repeating: .zero, count: (w / block) * (h / block))
        for y in 0..<h {
            for x in 0..<w {
                let p = bytes + (y * w + x) * 4
                cells[(y / block) * (w / block) + x / block] += SIMD3(Double(p[0]), Double(p[1]), Double(p[2]))
            }
        }
        return cells.map { $0 / Double(block * block) }
    }

    private func correlation(_ a: [SIMD3<Double>], _ b: [SIMD3<Double>]) -> Double {
        let x = a.map { $0.sum() }, y = b.map { $0.sum() }
        let mx = x.reduce(0, +) / Double(x.count), my = y.reduce(0, +) / Double(y.count)
        var xy = 0.0, xx = 0.0, yy = 0.0
        for (p, q) in zip(x, y) {
            xy += (p - mx) * (q - my)
            xx += (p - mx) * (p - mx)
            yy += (q - my) * (q - my)
        }
        return xy / max((xx * yy).squareRoot(), 1e-9)
    }
}
