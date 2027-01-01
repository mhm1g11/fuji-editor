import CryptoKit
import EditModel
import Foundation

/// Reads the preset files of LightCraft (.lcpreset), which can hold many presets.
/// The sliders have the same meaning here, because the render engine uses LightCraft's formulas.
public enum LightCraftImporter {
    public struct Result: Sendable {
        public var presets: [Preset]
        /// Settings that this app cannot use, with the names of the presets that have them.
        public var skipped: [(setting: String, presets: [String])]
    }

    public enum Failure: LocalizedError {
        case notAPresetFile(String)
        public var errorDescription: String? {
            switch self {
            case .notAPresetFile(let name): "\(name) is not a LightCraft preset file."
            }
        }
    }

    public static func read(_ data: Data, fileName: String) throws -> Result {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              root["format"] as? String == "lightcraft.preset", let list = root["presets"] as? [[String: Any]]
        else { throw Failure.notAPresetFile(fileName) }
        var presets: [Preset] = [], skipped: [String: [String]] = [:]
        for item in list {
            guard let settings = item["settings"] as? [String: Any] else { continue }
            let name = item["name"] as? String ?? "Unnamed", group = item["group"] as? String ?? ""
            let identifier = item["id"] as? String ?? "\(group)/\(name)"
            var reader = Reader(settings: settings)
            let (values, curves) = reader.read()
            presets.append(Preset(id: stableID(identifier), name: name, category: group.isEmpty ? "LightCraft" : group,
                                  isFavorite: item["favorite"] as? Bool ?? false, values: values, curves: curves))
            for setting in reader.skipped { skipped[setting, default: []].append(name) }
        }
        return Result(presets: presets, skipped: skipped.sorted { $0.key < $1.key }.map { ($0.key, $0.value) })
    }

    /// The same preset gets the same identifier each time, so a second import replaces the first.
    private static func stableID(_ text: String) -> UUID {
        if let id = UUID(uuidString: text) { return id }
        let b = Array(SHA256.hash(data: Data("lightcraft:\(text)".utf8)))
        return UUID(uuid: (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]))
    }

    private static let sliders: [(section: String, key: String, parameter: Parameter)] = {
        var list: [(String, String, Parameter)] = [
            ("light", "contrast", .contrast), ("light", "highlights", .highlights), ("light", "shadows", .shadows),
            ("light", "whites", .whites), ("light", "blacks", .blacks),
            ("color", "vibrance", .vibrance), ("color", "saturation", .saturation),
            ("effects", "texture", .texture), ("effects", "clarity", .clarity), ("effects", "dehaze", .dehaze),
            ("curve", "shadows", .curveShadows), ("curve", "darks", .curveDarks),
            ("curve", "lights", .curveLights), ("curve", "highlights", .curveHighlights),
            ("detail", "sharpen_amount", .sharpening), ("detail", "sharpen_masking", .sharpeningMask),
            ("detail", "nr_luminance", .noiseReduction), ("vignette", "amount", .vignette),
            ("grain", "amount", .grain), ("grain", "size", .grainSize),
            ("calibration", "shadows_tint", .calibrationShadowTint),
            ("calibration", "red_hue", .calibrationRedHue), ("calibration", "red_sat", .calibrationRedSaturation),
            ("calibration", "green_hue", .calibrationGreenHue), ("calibration", "green_sat", .calibrationGreenSaturation),
            ("calibration", "blue_hue", .calibrationBlueHue), ("calibration", "blue_sat", .calibrationBlueSaturation),
            ("grading.shadows", "hue", .shadowTintHue), ("grading.shadows", "sat", .shadowTintAmount),
            ("grading.midtones", "hue", .midtoneTintHue), ("grading.midtones", "sat", .midtoneTintAmount),
            ("grading.highlights", "hue", .highlightTintHue), ("grading.highlights", "sat", .highlightTintAmount),
        ]
        for color in MixerColor.allCases {
            let section = "mixer.\(color.rawValue)"
            list += [(section, "hue", color.hue), (section, "sat", color.saturation), (section, "lum", color.luminance)]
        }
        return list
    }()

    /// Settings without a slider here, and the value at which they do nothing.
    private static let fixed: [(section: String, key: String, neutral: Double, name: String)] = [
        ("curve", "refine_saturation", 100, "Curve saturation"), ("detail", "sharpen_radius", 1, "Sharpening radius"),
        ("detail", "sharpen_detail", 25, "Sharpening detail"), ("grading", "blending", 50, "Grading blending"),
        ("grading", "balance", 0, "Grading balance"), ("grading.shadows", "lum", 0, "Grading luminance"),
        ("grading.midtones", "lum", 0, "Grading luminance"), ("grading.highlights", "lum", 0, "Grading luminance"),
        ("grading.global", "sat", 0, "Global grading"), ("grading.global", "lum", 0, "Global grading"),
    ]

    private struct Reader {
        let settings: [String: Any]
        var skipped: Set<String> = []

        init(settings: [String: Any]) { self.settings = settings }

        /// `path` names nested objects with dots. A section that is switched off counts as absent.
        private func section(_ path: String) -> [String: Any]? {
            let off = settings["disabled_sections"] as? [String] ?? []
            var place = settings
            for name in path.split(separator: ".") {
                guard !off.contains(String(name)), let next = place[String(name)] as? [String: Any] else { return nil }
                place = next
            }
            return place
        }

        private func number(_ path: String, _ key: String) -> Double? {
            (section(path)?[key] as? NSNumber)?.doubleValue
        }

        mutating func read() -> (ParameterValues, Curves?) {
            var values = ParameterValues()
            func store(_ value: Double, _ parameter: Parameter) {
                values.stored[parameter] = min(max(value, parameter.range.lowerBound), parameter.range.upperBound)
            }
            for (path, key, parameter) in LightCraftImporter.sliders {
                if let value = number(path, key) { store(value, parameter) }
            }
            if let roughness = number("grain", "roughness") { store(roughness - 50, .grainRoughness) }
            // Exposure belongs to the photo, so a preset without one leaves it as it is.
            if let exposure = number("light", "exposure"), exposure != 0 { store(exposure, .exposure) }
            if section("wb")?["mode"] as? String == "custom" {
                // 6500 K stands for the white balance of the camera.
                if let kelvin = number("wb", "temp"), kelvin > 0 { store(1e6 / 6500 - 1e6 / kelvin, .temperature) }
                if let tint = number("wb", "tint") { store(tint, .tint) }
            }
            if settings["treatment"] as? String == "bw" {
                store(-100, .saturation)
                skipped.insert("Black and white mix")
            }

            for (path, key, neutral, name) in LightCraftImporter.fixed {
                if let value = number(path, key), value != neutral { skipped.insert(name) }
            }
            if let vignette = section("vignette"), vignette["amount"] as? Double ?? 0 != 0,
               [("midpoint", 50.0), ("roundness", 0), ("feather", 50)].contains(where: { (vignette[$0.0] as? Double ?? $0.1) != $0.1 }) {
                skipped.insert("Vignette shape")
            }
            for (key, name) in [("masks", "Masks"), ("point_colors", "Point colours"), ("spots", "Retouching")]
            where !(settings[key] as? [Any] ?? []).isEmpty { skipped.insert(name) }
            if settings["channel_mixer"] != nil { skipped.insert("Channel mixer") }
            if let profile = section("profile")?["id"] as? String, profile != "lc.color" { skipped.insert("Profile") }
            return (values, curves())
        }

        private func curves() -> Curves? {
            guard let section = section("curve") else { return nil }
            var result: Curves?
            for (key, channel) in [("master", CurveChannel.all), ("red", .red), ("green", .green), ("blue", .blue)] {
                guard let list = section[key] as? [[String: Any]] else { continue }
                let points = list.compactMap { point -> CurvePoint? in
                    guard let x = point["x"] as? Double, let y = point["y"] as? Double else { return nil }
                    return CurvePoint(min(max(x, 0), 1), min(max(y, 0), 1))
                }
                var curves = result ?? Curves()
                curves[channel] = points.count < 2 || points == [CurvePoint(0, 0), CurvePoint(1, 1)] ? [] : points
                result = curves
            }
            return result
        }
    }
}
