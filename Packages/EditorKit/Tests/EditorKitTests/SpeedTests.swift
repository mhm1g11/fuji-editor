import EditModel
import Foundation
import Metal
import XCTest
@testable import Presets
@testable import RawDecoding
@testable import RenderEngine

/// Prints how long the parts of a live picture take. Set SPEED_RAF to a RAF, and SPEED_PRESETS to a preset file of LightCraft
/// to use its "Standard Natural". Run it with `-c release` to see what an installed app does.
final class SpeedTests: XCTestCase {
    func testPrintTimes() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let raf = environment["SPEED_RAF"] else { throw XCTSkip("Set SPEED_RAF to a RAF file.") }
        let renderer = try Renderer()
        let decoded = try AppleDecoder().decode(URL(fileURLWithPath: raf), size: .preview(2560), device: renderer.device)
        let photo = try renderer.prepare(decoded.texture, camera: decoded.cameraJPEG, scale: decoded.scale)
        var edit = EditSettings([.grain: 40, .clarity: -15, .highlights: -60, .shadows: 25, .sharpening: 43, .dehaze: -4,
                                 .luminanceBlue: 60, .temperature: 2, .saturation: -10])
        if let file = environment["SPEED_PRESETS"] {
            let presets = try LightCraftImporter.read(Data(contentsOf: URL(fileURLWithPath: file)), fileName: file).presets
            edit = try XCTUnwrap(presets.first { $0.name == "Standard Natural" }).applied(to: EditSettings())
        }
        func time(_ name: String, _ work: () throws -> Void) rethrows {
            let start = Date()
            try work()
            print("SPEED \(name)", String(format: "%.1f ms", Date().timeIntervalSince(start) * 1000))
        }
        try time("maps and grain") { try renderer.warm(photo, settings: edit) }
        var curve = edit
        curve.curves.all = [CurvePoint(0, 0.1), CurvePoint(0.5, 0.55), CurvePoint(1, 1)]
        try time("tables") { _ = try photo.tables(for: curve) }
        var small: PreparedImage!
        try time("small photo") { small = try photo.reduced() }
        var thumbnail = edit
        thumbnail.values[.grain] = 0
        try time("first thumbnail") { _ = try renderer.renderImage(small, settings: thumbnail, space: .sRGB, size: (300, 450)) }
        thumbnail.values[.contrast] = 10
        try time("next thumbnail") { _ = try renderer.renderImage(small, settings: thumbnail, space: .sRGB, size: (300, 450)) }

        // An iPhone SE shows about 750 by 600 pixels of photo, a large iPhone about 1206 by 1700.
        for (width, height) in [(420, 630), (1130, 1700)] {
            let target = try renderer.makeTexture(.rgba8Unorm, width, height)
            func draw(_ name: String, _ settings: (Int) -> EditSettings) throws {
                let scratch = RenderScratch()
                var cpu: [Double] = [], gpu: [Double] = []
                for i in 0..<12 {
                    let buffer = try XCTUnwrap(renderer.makeCommandBuffer()), start = Date()
                    try renderer.encode(photo, to: target, settings: settings(i), space: .displayP3,
                                        frame: SIMD2(Float(width), Float(height)), scratch: scratch, onRefined: {}, in: buffer)
                    buffer.commit()
                    cpu.append(Date().timeIntervalSince(start) * 1000)
                    buffer.waitUntilCompleted()
                    gpu.append((buffer.gpuEndTime - buffer.gpuStartTime) * 1000)
                }
                print("SPEED \(width)x\(height) \(name)", String(format: "first %.1f + %.1f ms, then CPU %.1f (worst %.1f), GPU %.1f ms", cpu[0], gpu[0],
                      cpu.dropFirst().sorted()[5], cpu.dropFirst().max()!, gpu.dropFirst().sorted()[5]))
            }
            try draw("no edit") { EditSettings([.exposure: Double($0) / 10]) }
            func moving(_ parameter: Parameter, _ step: Double, without: [Parameter] = []) -> (Int) -> EditSettings {
                { i in
                    var s = edit
                    for p in without { s.values[p] = 0 }
                    s.values[parameter] = Double(i) * step
                    return s
                }
            }
            try draw("exposure", moving(.exposure, 0.1))
            try draw("exposure, no grain", moving(.exposure, 0.1, without: [.grain]))
            try draw("exposure, no sharpening", moving(.exposure, 0.1, without: [.sharpening]))
            try draw("exposure, no grain or sharpening", moving(.exposure, 0.1, without: [.grain, .sharpening]))
            try draw("contrast", moving(.contrast, 2))
            try draw("temperature", moving(.temperature, 3))
            try draw("grain size", moving(.grainSize, 4))
            try draw("noise reduction", moving(.noiseReduction, 5))
        }
    }
}
