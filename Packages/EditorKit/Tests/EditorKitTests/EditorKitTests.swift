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
        let image = try r.renderImage(flat(0.18, r), settings: EditSettings(), space: .sRGB)
        // 0.18 linear is 118 in sRGB. Rows 5 and 1090 lie in different strips.
        for y in [5, 1090] { for c in pixel(image, y: y) { XCTAssertEqual(c, 118, accuracy: 1) } }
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
                      String(format: "%.2f s", seconds), out.path)
            }
        }
    }
}
