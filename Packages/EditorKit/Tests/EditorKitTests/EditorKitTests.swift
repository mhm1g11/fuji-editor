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

    private func image(_ value: Float16, _ renderer: Renderer) throws -> PreparedImage {
        try renderer.prepare(flat(value, renderer))
    }

    /// Any photo, from a function of the position, 0 to 1.
    private func image(_ renderer: Renderer, width: Int = 300, height: Int = 200,
                       _ color: (Float, Float) -> SIMD3<Float>) throws -> PreparedImage {
        let texture = try makeTexture(renderer.device, format: .rgba16Float, width: width, height: height, usage: .shaderRead)
        var pixels: [Float16] = []
        for y in 0..<height {
            for x in 0..<width {
                let c = color((Float(x) + 0.5) / Float(width), (Float(y) + 0.5) / Float(height))
                pixels += [Float16(c.x), Float16(c.y), Float16(c.z), 1]
            }
        }
        pixels.withUnsafeBytes {
            texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0,
                            withBytes: $0.baseAddress!, bytesPerRow: width * 8)
        }
        return try renderer.prepare(texture)
    }

    private func pixel(_ image: CGImage, x: Int = 5, y: Int) -> [Int] {
        let data = image.dataProvider!.data! as Data
        let start = y * image.bytesPerRow + x * 4
        return (0..<3).map { Int(data[start + $0]) }
    }

    func testGreyStaysNeutralAndEncodesAsSRGB() throws {
        let r = try renderer()
        let photo = try r.renderImage(image(0.18, r), settings: EditSettings(toneCurve: .linear), space: .sRGB)
        // 0.18 linear is 118 in sRGB. Rows 5 and 1090 lie in different strips.
        for y in [5, 1090] { for c in pixel(photo, y: y) { XCTAssertEqual(c, 118, accuracy: 1) } }
    }

    func testCameraToneIsNeutralAndRisesToWhite() throws {
        let r = try renderer()
        var last = -1
        for light: Float16 in [0, 0.02, 0.05, 0.1, 0.2, 0.4, 0.8, 1.5, 4] {
            let p = pixel(try r.renderImage(image(light, r), settings: EditSettings(), space: .sRGB), y: 5)
            XCTAssertLessThanOrEqual(p.max()! - p.min()!, 1, "\(light)")
            XCTAssertGreaterThanOrEqual(p[1], last, "\(light)")
            last = p[1]
        }
        XCTAssertGreaterThanOrEqual(last, 254)
        // Without a camera JPEG to match, mid-grey stays close to mid-grey.
        let middle = try r.renderImage(image(0.18, r), settings: EditSettings(), space: .sRGB)
        XCTAssertEqual(pixel(middle, y: 5)[1], 120, accuracy: 2)
    }

    func testOneStopDoublesLinearLight() throws {
        let r = try renderer()
        let up = try r.renderImage(image(0.18, r), settings: EditSettings([.exposure: 1]), space: .sRGB)
        let reference = try r.renderImage(image(0.36, r), settings: EditSettings(), space: .sRGB)
        XCTAssertEqual(pixel(up, y: 5)[1], pixel(reference, y: 5)[1], accuracy: 1)
    }

    func testWarmerRaisesRedAndLowersBlue() throws {
        let r = try renderer()
        let p = pixel(try r.renderImage(image(0.18, r), settings: EditSettings([.temperature: 50]), space: .sRGB), y: 5)
        XCTAssertGreaterThan(p[0], p[1])
        XCTAssertLessThan(p[2], p[1])
    }
}

/// The adjustments, the crop and the brush on made-up photos.
extension RenderTests {
    func testEachSliderMovesThePhotoTheRightWay() throws {
        let r = try renderer()
        // A ramp over ten stops, with a little colour.
        let ramp = try image(r) { x, _ in SIMD3(1.1, 1, 0.9) * exp2(x * 10 - 8) }
        func row(_ values: ParameterValues) throws -> [[Int]] {
            let photo = try r.renderImage(ramp, settings: EditSettings(values), space: .sRGB)
            return stride(from: 2, to: 300, by: 4).map { pixel(photo, x: $0, y: 100) }
        }
        let neutral = try row([:])
        func brightness(_ row: [[Int]]) -> Int { row.reduce(0) { $0 + $1[1] } }
        func colour(_ row: [[Int]]) -> Int { row.reduce(0) { $0 + $1.max()! - $1.min()! } }
        for parameter in [Parameter.exposure, .highlights, .shadows, .whites, .blacks] {
            let step = parameter == .exposure ? 1.0 : 100
            XCTAssertGreaterThan(brightness(try row([parameter: step])), brightness(neutral), parameter.rawValue)
            XCTAssertLessThan(brightness(try row([parameter: -step])), brightness(neutral), parameter.rawValue)
        }
        for parameter in [Parameter.saturation, .vibrance] {
            XCTAssertGreaterThan(colour(try row([parameter: 60])), colour(neutral), parameter.rawValue)
            XCTAssertLessThan(colour(try row([parameter: -60])), colour(neutral), parameter.rawValue)
        }
        for p in try row([.saturation: -100]) { XCTAssertLessThanOrEqual(p.max()! - p.min()!, 1) }
        // Even the strongest settings never make a darker part brighter than a lighter one.
        let extreme = try row([.highlights: -100, .whites: -100, .shadows: 100, .blacks: 100]).map { $0[1] }
        for (a, b) in zip(extreme, extreme.dropFirst()) { XCTAssertLessThanOrEqual(a, b + 1) }
    }

    func testMixerChangesOnlyItsColour() throws {
        let r = try renderer()
        // Blue on the left, skin on the right.
        let photo = try image(r) { x, _ in x < 0.5 ? SIMD3(0.05, 0.1, 0.35) : SIMD3(0.3, 0.17, 0.1) }
        let before = try r.renderImage(photo, settings: EditSettings(), space: .sRGB)
        let after = try r.renderImage(photo, settings: EditSettings([.saturationBlue: -100]), space: .sRGB)
        func colour(_ image: CGImage, _ x: Int) -> Int { let p = pixel(image, x: x, y: 100); return p.max()! - p.min()! }
        XCTAssertLessThan(colour(after, 50), colour(before, 50) / 2)
        XCTAssertEqual(colour(after, 250), colour(before, 250), accuracy: 2)
    }

    func testEffectsRenderAndStayLocal() throws {
        let r = try renderer()
        let photo = try image(r) { x, y in SIMD3(repeating: 0.1 + 0.1 * (sin(x * 60) * sin(y * 40))) }
        let neutral = try r.renderImage(photo, settings: EditSettings(), space: .sRGB)
        for parameter in [Parameter.clarity, .dehaze, .sharpening, .noiseReduction, .grain, .vignette, .contrast, .tint] {
            let edited = try r.renderImage(photo, settings: EditSettings([parameter: 80]), space: .sRGB)
            let changed = stride(from: 0, to: 300, by: 7).contains { pixel(edited, x: $0, y: 3) != pixel(neutral, x: $0, y: 3) }
            XCTAssertTrue(changed, parameter.rawValue)
        }
        let dark = try r.renderImage(photo, settings: EditSettings([.vignette: -100]), space: .sRGB)
        for (a, b) in zip(pixel(dark, x: 150, y: 100), pixel(neutral, x: 150, y: 100)) { XCTAssertEqual(a, b, accuracy: 1) }
        XCTAssertLessThan(pixel(dark, x: 299, y: 199)[1], pixel(neutral, x: 299, y: 199)[1])
    }

    func testCurve() throws {
        XCTAssertEqual(Curves.evaluate([], at: 0.3), 0.3)
        XCTAssertEqual(Curves.evaluate([CurvePoint(0, 0), CurvePoint(0.5, 0.7), CurvePoint(1, 1)], at: 0.5), 0.7, accuracy: 1e-9)
        let r = try renderer()
        var settings = EditSettings()
        settings.curves.all = [CurvePoint(0, 1), CurvePoint(1, 0)]
        let inverted = pixel(try r.renderImage(image(0.1, r), settings: settings, space: .sRGB), y: 5)
        let plain = pixel(try r.renderImage(image(0.1, r), settings: EditSettings(), space: .sRGB), y: 5)
        XCTAssertEqual(inverted[1], 255 - plain[1], accuracy: 2)
    }

    func testCropTurnAndSize() throws {
        let r = try renderer()
        // Red grows to the right and green to the bottom.
        let photo = try image(r) { x, y in SIMD3(x, y, 0.2) * 0.5 }
        var settings = EditSettings(toneCurve: .linear)
        let whole = try r.renderImage(photo, settings: settings, space: .sRGB)
        settings.geometry.turn()
        let turned = try r.renderImage(photo, settings: settings, space: .sRGB)
        XCTAssertEqual([turned.width, turned.height], [200, 300])
        // Clockwise, the top left goes to the top right.
        for (a, b) in zip(pixel(turned, x: 195, y: 10), pixel(whole, x: 10, y: 4)) { XCTAssertEqual(a, b, accuracy: 2) }

        settings.geometry = Geometry()
        settings.geometry.setAspect(.square, width: 300, height: 200)
        XCTAssertEqual(settings.geometry.croppedSize(width: 300, height: 200).width, 200, accuracy: 1e-9)
        let square = try r.renderImage(photo, settings: settings, space: .sRGB, size: (64, 64))
        XCTAssertEqual([square.width, square.height], [64, 64])
        for (a, b) in zip(pixel(square, x: 32, y: 32), pixel(whole, x: 150, y: 100)) { XCTAssertEqual(a, b, accuracy: 3) }
    }

    func testWhiteSquareShowsTheWholePhoto() throws {
        let r = try renderer()
        for (width, height) in [(300, 200), (200, 300)] {
            let photo = try image(r, width: width, height: height) { x, y in SIMD3(x, y, 0.2) * 0.5 }
            var settings = EditSettings([.grain: 50, .vignette: -50])
            let whole = try r.renderImage(photo, settings: settings, space: .sRGB)
            settings.geometry.setAspect(.square, width: Double(width), height: Double(height))
            settings.geometry.setAspect(.whiteSquare, width: Double(width), height: Double(height))
            let square = try r.renderImage(photo, settings: settings, space: .sRGB)
            XCTAssertEqual([square.width, square.height], [300, 300])
            let left = (300 - width) / 2, top = (300 - height) / 2
            for y in stride(from: 0, to: 300, by: 7) {
                for x in stride(from: 0, to: 300, by: 7) {
                    let inside = (left..<left + width).contains(x) && (top..<top + height).contains(y)
                    let expected = inside ? pixel(whole, x: x - left, y: y - top) : [255, 255, 255]
                    for (a, b) in zip(pixel(square, x: x, y: y), expected) { XCTAssertEqual(a, b, accuracy: inside ? 2 : 0, "\(x) \(y)") }
                }
            }
            // The edges of the photo touch the bars, also at a size that does not divide evenly.
            let small = try r.renderImage(photo, settings: settings, space: .sRGB, size: (64, 64))
            for i in 0..<64 {
                let bar = width > height ? [(i, 9), (i, 53)] : [(9, i), (53, i)]
                for (x, y) in bar { XCTAssertEqual(pixel(small, x: x, y: y), [255, 255, 255], "\(x) \(y)") }
                let edge = width > height ? [(i, 10), (i, 52)] : [(10, i), (52, i)]
                for (x, y) in edge { XCTAssertLessThan(pixel(small, x: x, y: y)[2], 200, "\(x) \(y)") }
            }
        }
    }

    /// The app sets a crop on a small copy, 1707 by 2560, which is not exactly 2 to 3.
    func testSquareCropStaysSquareAtFullSize() {
        var g = Geometry()
        g.setAspect(.square, width: 1707, height: 2560)
        let size = g.pictureSize(width: 5152, height: 7728)
        XCTAssertEqual(size.width, size.height, accuracy: 1e-6)
        XCTAssertEqual(size.width, 5152, accuracy: 1.01)
        let pixels = ExportSize.full.pixels(width: size.width, height: size.height)
        XCTAssertEqual(pixels.width, pixels.height)
    }

    func testStraightenedCropHasNoEmptyCorner() {
        for angle in [-45.0, -7, 3, 30] {
            for aspect in CropAspect.allCases {
                var g = Geometry()
                g.straighten = angle
                g.setAspect(aspect, width: 7728, height: 5152)
                XCTAssertTrue(g.fits(width: 7728, height: 5152), "\(aspect) \(angle)")
                XCTAssertGreaterThan(g.crop.width, 0.2, "\(aspect) \(angle)")
                if let ratio = g.lockedRatio {
                    let size = g.croppedSize(width: 7728, height: 5152)
                    XCTAssertEqual(size.width / size.height, ratio, accuracy: 1e-6)
                }
            }
        }
    }

    func testStripsMatchOneRender() throws {
        let r = try renderer()
        // Filters read neighbours, so a seam would show at row 512.
        let photo = try image(r, width: 64, height: 700) { x, y in SIMD3(repeating: 0.1 + 0.05 * sin(y * 900)) }
        let settings = EditSettings([.sharpening: 100, .noiseReduction: 50, .clarity: 50, .vignette: -50])
        let strips = try r.renderImage(photo, settings: settings, space: .sRGB)
        let target = try r.makeTexture(.rgba8Unorm, 64, 700)
        let buffer = r.makeCommandBuffer()!
        try r.encode(photo, to: target, settings: settings, space: .sRGB, frame: SIMD2(64, 700), scratch: RenderScratch(), in: buffer)
        buffer.commit()
        buffer.waitUntilCompleted()
        var row = [UInt8](repeating: 0, count: 256)
        for y in 505..<520 {
            target.getBytes(&row, bytesPerRow: 256, from: MTLRegionMake2D(0, y, 64, 1), mipmapLevel: 0)
            XCTAssertEqual(pixel(strips, x: 20, y: y), (80..<83).map { Int(row[$0]) }, "row \(y)")
        }
    }

    /// A live picture may start with parts of the last edit, but it must end equal to the export.
    func testLivePictureBecomesExact() throws {
        let r = try renderer()
        let photo = try image(r, width: 300, height: 200) { x, y in SIMD3(x + 0.05, 0.3, y + 0.05) * 0.4 }
        let target = try r.makeTexture(.rgba8Unorm, 300, 200), scratch = RenderScratch()
        func live(_ settings: EditSettings, _ onRefined: @escaping @Sendable () -> Void) throws -> [UInt8] {
            let buffer = r.makeCommandBuffer()!
            try r.encode(photo, to: target, settings: settings, space: .sRGB, frame: SIMD2(300, 200), scratch: scratch,
                         onRefined: onRefined, in: buffer)
            buffer.commit()
            buffer.waitUntilCompleted()
            var bytes = [UInt8](repeating: 0, count: 300 * 200 * 4)
            target.getBytes(&bytes, bytesPerRow: 1200, from: MTLRegionMake2D(0, 0, 300, 200), mipmapLevel: 0)
            return bytes
        }
        _ = try live(EditSettings()) {}
        let edit = EditSettings([.temperature: 40, .shadows: 60, .grain: 60, .grainSize: 30])
        let refined = expectation(description: "maps and grain")
        refined.expectedFulfillmentCount = 2
        _ = try live(edit) { refined.fulfill() }
        wait(for: [refined], timeout: 20)
        let result = try live(edit) { XCTFail("Nothing is left to refine.") }
        let export = try r.renderImage(photo, settings: edit, space: .sRGB)
        for (x, y) in [(5, 5), (150, 100), (290, 190), (80, 160)] {
            XCTAssertEqual((0..<3).map { Int(result[(y * 300 + x) * 4 + $0]) }, pixel(export, x: x, y: y))
        }
    }

    func testMaskChangesOnlyThePaintedArea() throws {
        let r = try renderer()
        let photo = try image(r) { _, _ in SIMD3(repeating: 0.05) }
        let stroke = Stroke(points: [Point(0.2, 0.5), Point(0.3, 0.5)], radius: 0.1, hardness: 0.8, flow: 1)
        var settings = EditSettings(masks: [Mask(name: "1", strokes: [stroke], values: [.exposure: 2])])
        func values() throws -> [Int] {
            let image = try r.renderImage(photo, settings: settings, space: .sRGB)
            return [75, 250].map { pixel(image, x: $0, y: 100)[1] }
        }
        let plain = pixel(try r.renderImage(photo, settings: EditSettings(), space: .sRGB), x: 75, y: 100)[1]
        let painted = try values()
        XCTAssertGreaterThan(painted[0], plain + 40)
        XCTAssertEqual(painted[1], plain, accuracy: 1)
        settings.masks[0].isInverted = true
        for (a, b) in zip(try values(), painted.reversed()) { XCTAssertEqual(a, b, accuracy: 1) }
        settings.masks[0].isInverted = false
        settings.masks[0].strokes.append(Stroke(points: stroke.points, radius: 0.12, hardness: 1, flow: 1, erases: true))
        for value in try values() { XCTAssertEqual(value, plain, accuracy: 1) }
    }

    func testLivePaintingEqualsRedrawing() throws {
        let r = try renderer()
        let points = (0..<40).map { Point(0.1 + Double($0) * 0.02, 0.5 + 0.2 * sin(Double($0) / 5)) }
        let first = Stroke(points: points, radius: 0.06, hardness: 0.2, flow: 0.3, opacity: 0.8)
        let second = Stroke(points: points.reversed().dropLast(10), radius: 0.04, flow: 0.5, erases: true)
        let live = try MaskPainter(r, width: 300, height: 200), fresh = try MaskPainter(r, width: 300, height: 200)
        for n in stride(from: 1, through: 40, by: 3) {
            var part = first
            part.points = Array(points.prefix(n))
            live.update([Mask(name: "1", strokes: [part])])
        }
        live.update([Mask(name: "1", strokes: [first])])
        for n in [1, 9, 30] {
            var part = second
            part.points = Array(second.points.prefix(n))
            live.update([Mask(name: "1", strokes: [first, part])])
        }
        func compare(_ strokes: [Stroke]) {
            live.update([Mask(name: "1", strokes: strokes)])
            fresh.update([Mask(name: "1", strokes: [])])
            fresh.update([Mask(name: "1", strokes: strokes)])
            let a = bytes(live, r), b = bytes(fresh, r)
            XCTAssertGreaterThan(a.max()!, 150)
            XCTAssertLessThanOrEqual(zip(a, b).map { abs(Int($0) - Int($1)) }.max()!, 1)
        }
        compare([first, second])
        // The sliders can change the last stroke, and it can grow or get a next one afterwards.
        var changed = second
        changed.radius = 0.09
        changed.hardness = 0.9
        changed.opacity = 0.5
        compare([first, changed])
        changed.points.append(Point(0.5, 0.1))
        compare([first, changed])
        compare([first, changed, first])
    }

    private func bytes(_ painter: MaskPainter, _ r: Renderer) -> [UInt8] {
        let done = r.makeCommandBuffer()!
        done.commit()
        done.waitUntilCompleted()
        var result = [UInt8](repeating: 0, count: 300 * 200)
        painter.texture.getBytes(&result, bytesPerRow: 300, bytesPerImage: 0,
                                 from: MTLRegionMake2D(0, 0, 300, 200), mipmapLevel: 0, slice: 0)
        return result
    }

    /// Dabs overlap a lot, and must not turn a soft edge into a hard one.
    func testBrushValuesShapeTheStroke() throws {
        let r = try renderer(), painter = try MaskPainter(r, width: 300, height: 200)
        /// The mask across a long stroke with a radius of 60 pixels, at a distance from its middle.
        func across(_ distance: Int, hardness: Double = 0, flow: Double = 1, opacity: Double = 1) -> Double {
            let stroke = Stroke(points: [Point(0.1, 0.5), Point(0.9, 0.5)], radius: 0.2, hardness: hardness, flow: flow, opacity: opacity)
            painter.update([Mask(name: "1", strokes: [stroke])])
            return Double(bytes(painter, r)[(100 + distance) * 300 + 150]) / 255
        }
        XCTAssertEqual(across(0), 1, accuracy: 0.02)
        XCTAssertEqual(across(30), 0.5, accuracy: 0.04)
        XCTAssertEqual(across(45), 0.16, accuracy: 0.04)
        XCTAssertEqual(across(45, hardness: 1), 1, accuracy: 0.02)
        XCTAssertEqual(across(0, hardness: 1, flow: 0.5), 0.75, accuracy: 0.05)
        XCTAssertEqual(across(0, hardness: 1, flow: 0.25), 0.44, accuracy: 0.05)
        XCTAssertEqual(across(0, opacity: 0.4), 0.4, accuracy: 0.02)
        XCTAssertEqual(across(65, hardness: 1), 0, accuracy: 0.01)
    }

    func testEditSurvivesSaving() throws {
        var settings = EditSettings([.exposure: 0.7, .hueBlue: -20], masks: [Mask(name: "Sky", strokes: [Stroke(points: [Point(0.1, 0.2)])])])
        settings.curves.red = [CurvePoint(0, 0.1), CurvePoint(1, 1)]
        settings.geometry.setAspect(.fourFive, width: 7728, height: 5152)
        let data = try JSONEncoder().encode(settings)
        XCTAssertEqual(try JSONDecoder().decode(EditSettings.self, from: data), settings)
        // Unknown names and missing parts do no harm.
        let other = Data(#"{"values": {"exposure": 1, "fromTheFuture": 3}}"#.utf8)
        XCTAssertEqual(try JSONDecoder().decode(EditSettings.self, from: other), EditSettings([.exposure: 1]))
        XCTAssertEqual(Set(Parameter.allCases.map(\.title)).count, Parameter.allCases.count - 16)
        XCTAssertEqual(MixerColor.allCases.map(\.hue).first, .hueRed)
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
                let prepared = try renderer.prepare(image.texture, camera: image.cameraJPEG, scale: image.scale)
                XCTAssertTrue(prepared.look.isFitted, "\(file.lastPathComponent) \(decoder.kind)")
                let out = output
                    .appendingPathComponent("\(file.deletingPathExtension().lastPathComponent)-\(decoder.kind.rawValue).jpg")
                try JPEGExporter.export(prepared, settings: EditSettings(), options: ExportOptions(), metadataFrom: file,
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
