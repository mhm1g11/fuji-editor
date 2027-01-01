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
        XCTAssertEqual(preset.values[.sharpening], 40)
        XCTAssertEqual(preset.values[.hueBlue], -15)
        XCTAssertEqual(preset.values[.shadowTintHue], 264)
        XCTAssertNil(preset.values.stored[.saturation])
        XCTAssertEqual(preset.curves?.all, [CurvePoint(0, 25.0 / 255), CurvePoint(1, 240.0 / 255)])
        XCTAssertEqual(preset.curves?.red, [])
        XCTAssertEqual(result.skipped.count, 3, "\(result.skipped)")
        XCTAssertThrowsError(try LightroomImporter.read(Data("<a/>".utf8), fileName: "a.xmp"))
    }
}
