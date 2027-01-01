import EditModel
import Foundation
import XCTest
@testable import Presets

final class PresetTests: XCTestCase {
    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testPresetChangesOnlyWhatItContains() {
        let edit = EditSettings([.exposure: 1, .contrast: 20, .saturation: 5])
        let partial = Preset(name: "A", values: ParameterValues([.contrast: 0, .grain: 30])).applied(to: edit)
        XCTAssertEqual(partial, EditSettings([.exposure: 1, .saturation: 5, .grain: 30]))

        // A saved look replaces the whole look, but keeps the exposure of the photo.
        let look = Preset(name: "B", category: "C", from: EditSettings([.exposure: -2, .vignette: -10]), includesPerPhoto: false)
        XCTAssertEqual(look.applied(to: edit), EditSettings([.exposure: 1, .vignette: -10]))
    }

    func testStoreSavesRenamesAndDeletes() throws {
        let url = try folder()
        let store = try PresetStore(folder: url)
        var preset = Preset(name: "Street/night", values: [.contrast: 12])
        try store.save(preset)
        preset.name = "Night"
        try store.save(preset)
        let again = try PresetStore(folder: url)
        XCTAssertEqual(again.presets.map(\.name), ["Night"])
        XCTAssertEqual(again.presets, store.presets)
        try again.delete(preset.id)
        XCTAssertEqual(try PresetStore(folder: url).presets, [])
    }

    func testDamagedFileIsReported() throws {
        let url = try folder()
        try Data("{".utf8).write(to: url.appendingPathComponent("broken.json"))
        try Data(#"{"name": "By hand", "values": {"contrast": 900}}"#.utf8).write(to: url.appendingPathComponent("hand.json"))
        let store = try PresetStore(folder: url)
        XCTAssertEqual(store.problems.count, 1)
        XCTAssertEqual(store.presets.first?.values[.contrast], 100)
        // The identifier stays the same after the first read.
        XCTAssertEqual(try PresetStore(folder: url).presets.first?.id, store.presets.first?.id)
    }

    func testSyncExchangesAndDeletes() throws {
        let cloud = try folder()
        let phone = try PresetStore(folder: folder()), other = try PresetStore(folder: folder())
        let a = Preset(name: "A", values: [.contrast: 1]), b = Preset(name: "B", values: [.contrast: 2])
        try phone.save(a)
        try other.save(b)
        try phone.sync(with: cloud)
        try other.sync(with: cloud)
        try phone.sync(with: cloud)
        XCTAssertEqual(phone.presets.map(\.name), ["A", "B"])
        XCTAssertEqual(other.presets.map(\.name), ["A", "B"])
        try phone.delete(b.id)
        try phone.sync(with: cloud)
        try other.sync(with: cloud)
        XCTAssertEqual(other.presets.map(\.name), ["A"])
        // A damaged file must not look like a deleted preset.
        let file = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: cloud, includingPropertiesForKeys: nil).first)
        try Data("{".utf8).write(to: file)
        try other.sync(with: cloud)
        XCTAssertEqual(other.presets.map(\.name), ["A"])
        XCTAssertEqual(other.problems.count, 1)
    }

    func testLightroomPreset() throws {
        let xmp = """
        <x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
        <rdf:Description rdf:about="" xmlns:crs="http://ns.adobe.com/camera-raw-settings/1.0/"
          crs:PresetType="Normal" crs:ProcessVersion="11.0" crs:Exposure2012="+0.35" crs:Contrast2012="-12"
          crs:Shadows2012="+40" crs:Sharpness="60" crs:HueAdjustmentBlue="-15" crs:ParametricShadows="-8"
          crs:SplitToningShadowHue="240" crs:SplitToningShadowSaturation="10" crs:Temperature="5200"
          crs:LensProfileEnable="0" crs:ConvertToGrayscale="False">
         <crs:Name><rdf:Alt><rdf:li xml:lang="x-default">Soft film</rdf:li></rdf:Alt></crs:Name>
         <crs:Group><rdf:Alt><rdf:li xml:lang="x-default">Travel</rdf:li></rdf:Alt></crs:Group>
         <crs:ToneCurvePV2012><rdf:Seq><rdf:li>0, 25</rdf:li><rdf:li>255, 240</rdf:li></rdf:Seq></crs:ToneCurvePV2012>
         <crs:ToneCurvePV2012Red><rdf:Seq><rdf:li>0, 0</rdf:li><rdf:li>255, 255</rdf:li></rdf:Seq></crs:ToneCurvePV2012Red>
         <crs:Look><rdf:Description crs:Name="Adobe Color"><crs:Parameters><rdf:Description crs:Contrast2012="99"/></crs:Parameters></rdf:Description></crs:Look>
        </rdf:Description></rdf:RDF></x:xmpmeta>
        """
        let result = try LightroomImporter.read(Data(xmp.utf8), fileName: "x.xmp")
        let preset = result.preset
        XCTAssertEqual(preset.name, "Soft film")
        XCTAssertEqual(preset.category, "Travel")
        XCTAssertEqual(preset.values[.exposure], 0.35)
        XCTAssertEqual(preset.values[.contrast], -12)
        XCTAssertEqual(preset.values[.shadows], 40)
        XCTAssertEqual(preset.values[.sharpening], 60)
        XCTAssertEqual(preset.values[.hueBlue], -15)
        XCTAssertEqual(preset.values[.shadowTintHue], 240)
        XCTAssertEqual(preset.values[.curveShadows], -8)
        XCTAssertNil(preset.values.stored[.saturation])
        XCTAssertEqual(preset.curves?.all, [CurvePoint(0, 25.0 / 255), CurvePoint(1, 240.0 / 255)])
        XCTAssertEqual(preset.curves?.red, [])
        XCTAssertEqual(result.skipped.count, 2, "\(result.skipped)")
        XCTAssertThrowsError(try LightroomImporter.read(Data("<a/>".utf8), fileName: "a.xmp"))
    }

    func testLightCraftPresets() throws {
        let json = """
        {"format": "lightcraft.preset", "version": 1, "presets": [
          {"id": "one", "name": "Warm", "group": "Mine", "favorite": true, "settings": {
            "wb": {"mode": "custom", "temp": 7000, "tint": 4}, "light": {"exposure": 0, "contrast": 12, "blacks": 0},
            "mixer": {"aqua": {"hue": 10, "sat": -5, "lum": 3}}, "grain": {"amount": 20, "size": 40, "roughness": 65},
            "curve": {"master": [{"x": 0, "y": 0.1}, {"x": 1, "y": 0.9}], "red": [{"x": 0, "y": 0}, {"x": 1, "y": 1}]},
            "vignette": {"amount": -10, "midpoint": 30}, "detail": {"sharpen_amount": 43, "sharpen_radius": 1}}},
          {"id": "two", "name": "Grey", "group": "", "settings": {"treatment": "bw", "light": {"contrast": 5},
            "disabled_sections": ["light"]}}]}
        """
        let result = try LightCraftImporter.read(Data(json.utf8), fileName: "x.lcpreset")
        XCTAssertEqual(result.presets.map(\.name), ["Warm", "Grey"])
        let warm = result.presets[0], grey = result.presets[1]
        XCTAssertEqual(warm.category, "Mine")
        XCTAssertTrue(warm.isFavorite)
        XCTAssertEqual(warm.values[.temperature], 1e6 / 6500 - 1e6 / 7000, accuracy: 1e-9)
        XCTAssertEqual(warm.values[.tint], 4)
        XCTAssertNil(warm.values.stored[.exposure])
        XCTAssertEqual(warm.values.stored[.blacks], 0)
        XCTAssertEqual([warm.values[.hueAqua], warm.values[.saturationAqua], warm.values[.luminanceAqua]], [10, -5, 3])
        XCTAssertEqual([warm.values[.grainSize], warm.values[.grainRoughness], warm.values[.sharpening]], [40, 15, 43])
        XCTAssertEqual(warm.curves?.all, [CurvePoint(0, 0.1), CurvePoint(1, 0.9)])
        XCTAssertEqual(warm.curves?.red, [])
        XCTAssertEqual(grey.values.stored, [.saturation: -100])
        XCTAssertEqual(result.skipped.map(\.setting), ["Black and white mix", "Vignette shape"])
        // A second import replaces the first.
        XCTAssertEqual(try LightCraftImporter.read(Data(json.utf8), fileName: "x").presets.map(\.id), result.presets.map(\.id))
        XCTAssertThrowsError(try LightCraftImporter.read(Data("{}".utf8), fileName: "a.lcpreset"))
    }
}
