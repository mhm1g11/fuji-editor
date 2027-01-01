import EditModel
import Foundation

/// Reads a Lightroom preset (XMP). Values carry over, but the look is only close,
/// because Adobe does not publish its formulas. LightCraft's, which this app uses, come near.
public enum LightroomImporter {
    public struct Result: Sendable {
        public var preset: Preset
        /// Settings in the file that this app cannot use, in plain words.
        public var skipped: [String]
    }

    public enum Failure: LocalizedError {
        case notAPreset(String)
        public var errorDescription: String? {
            switch self {
            case .notAPreset(let name): "\(name) is not a Lightroom preset."
            }
        }
    }

    public static func read(_ data: Data, fileName: String) throws -> Result {
        let reader = Reader()
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.shouldReportNamespacePrefixes = true
        parser.delegate = reader
        guard parser.parse(), !reader.settings.isEmpty || !reader.lists.isEmpty else { throw Failure.notAPreset(fileName) }

        var settings = reader.settings
        var stored: [Parameter: Double] = [:]
        var skipped: [String] = []
        func take(_ name: String) -> Double? {
            guard let text = settings.removeValue(forKey: name) else { return nil }
            return Double(text.replacingOccurrences(of: "+", with: "")).flatMap { $0.isFinite ? $0 : nil }
        }

        for (name, parameter) in direct { stored[parameter] = take(name) }
        for color in MixerColor.allCases {
            let name = color.rawValue.capitalized
            stored[color.hue] = take("HueAdjustment" + name)
            stored[color.saturation] = take("SaturationAdjustment" + name)
            stored[color.luminance] = take("LuminanceAdjustment" + name)
        }
        stored[.grainRoughness] = take("GrainFrequency").map { $0 - 50 }
        let tints: [(String, Parameter, String, Parameter)] = [
            ("SplitToningShadowHue", .shadowTintHue, "SplitToningShadowSaturation", .shadowTintAmount),
            ("ColorGradeMidtoneHue", .midtoneTintHue, "ColorGradeMidtoneSat", .midtoneTintAmount),
            ("SplitToningHighlightHue", .highlightTintHue, "SplitToningHighlightSaturation", .highlightTintAmount),
        ]
        for (hueName, hue, amountName, amount) in tints {
            let angle = take(hueName)
            guard let strength = take(amountName) else { continue }
            stored[amount] = strength
            stored[hue] = angle ?? 0
        }
        let grey = [settings.removeValue(forKey: "ConvertToGrayscale"), settings.removeValue(forKey: "Treatment")]
        if grey.contains(where: { $0?.lowercased() == "true" || $0 == "Black & White" }) { stored[.saturation] = -100 }

        var curves: Curves?
        for (name, channel) in [("ToneCurvePV2012", CurveChannel.all), ("ToneCurvePV2012Red", .red),
                                ("ToneCurvePV2012Green", .green), ("ToneCurvePV2012Blue", .blue)] {
            guard let list = reader.lists[name] else { continue }
            let points = list.compactMap { text -> CurvePoint? in
                let parts = text.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
                guard parts.count == 2, parts.allSatisfy({ (0...255).contains($0) }) else { return nil }
                return CurvePoint(parts[0] / 255, parts[1] / 255)
            }
            var result = curves ?? Curves()
            result[channel] = points == [CurvePoint(0, 0), CurvePoint(1, 1)] || points.count < 2 ? [] : points
            curves = result
        }

        if reader.hasLook { skipped.append("Adobe profile \"\(reader.lookName ?? "unnamed")\", which often makes most of the look") }
        if reader.hasMasks { skipped.append("Masks") }
        let name = settings["Name"] ?? reader.name ?? (fileName as NSString).deletingPathExtension
        for (key, value) in settings.sorted(by: { $0.key < $1.key }) where !housekeeping.contains(key) && !isNeutral(key, value) {
            skipped.append("\(words(key)) \(value)")
        }
        let preset = Preset(name: name.isEmpty ? fileName : name, category: reader.group ?? "Lightroom",
                            values: clamped(stored), curves: curves)
        return Result(preset: preset, skipped: skipped)
    }

    private static let direct: [(String, Parameter)] = [
        ("Exposure2012", .exposure), ("Contrast2012", .contrast), ("Highlights2012", .highlights),
        ("Shadows2012", .shadows), ("Whites2012", .whites), ("Blacks2012", .blacks), ("Clarity2012", .clarity),
        ("Dehaze", .dehaze), ("Vibrance", .vibrance), ("Saturation", .saturation),
        ("IncrementalTemperature", .temperature), ("IncrementalTint", .tint),
        ("LuminanceSmoothing", .noiseReduction), ("GrainAmount", .grain), ("GrainSize", .grainSize),
        ("PostCropVignetteAmount", .vignette), ("Texture", .texture), ("Sharpness", .sharpening),
        ("SharpenEdgeMasking", .sharpeningMask), ("ParametricShadows", .curveShadows), ("ParametricDarks", .curveDarks),
        ("ParametricLights", .curveLights), ("ParametricHighlights", .curveHighlights), ("ShadowTint", .calibrationShadowTint),
        ("RedHue", .calibrationRedHue), ("RedSaturation", .calibrationRedSaturation), ("GreenHue", .calibrationGreenHue),
        ("GreenSaturation", .calibrationGreenSaturation), ("BlueHue", .calibrationBlueHue),
        ("BlueSaturation", .calibrationBlueSaturation),
    ]

    /// Facts about the file and details that do nothing without their main setting.
    private static let housekeeping: Set<String> = [
        "Name", "ShortName", "SortName", "Group", "Description", "PresetType", "Cluster", "UUID", "Version", "ProcessVersion",
        "Copyright", "ContactInfo", "CameraModelRestriction", "HasSettings", "HasCrop", "AlreadyApplied", "RawFileName",
        "ToneCurveName2012", "ToneCurveName", "CompatibleVersion", "RequiresRGBTables", "ShowInPresets",
        "ShowInQuickActions", "WhiteBalance", "AutoLateralCA", "SharpenRadius", "SharpenDetail",
        "LuminanceNoiseReductionDetail", "LuminanceNoiseReductionContrast", "ColorNoiseReduction",
        "ColorNoiseReductionDetail", "ColorNoiseReductionSmoothness", "PostCropVignetteMidpoint", "PostCropVignetteFeather",
        "PostCropVignetteRoundness", "PostCropVignetteStyle", "PostCropVignetteHighlightContrast", "ColorGradeBlending",
        "ParametricShadowSplit", "ParametricMidtoneSplit", "ParametricHighlightSplit", "OverrideLookVignette",
    ]

    private static func isNeutral(_ key: String, _ value: String) -> Bool {
        if key.hasPrefix("Supports") || (key.hasPrefix("Defringe") && key.contains("Hue")) { return true }
        if ["", "false", "adobe standard", "default", "none"].contains(value.lowercased()) { return true }
        return Double(value.replacingOccurrences(of: "+", with: "")) == 0
    }

    private static func clamped(_ stored: [Parameter: Double]) -> ParameterValues {
        ParameterValues(stored.reduce(into: [:]) { result, item in
            let range = item.key.range
            result[item.key] = min(max(item.value, range.lowerBound), range.upperBound)
        })
    }

    /// "ParametricShadows" becomes "Parametric shadows".
    private static func words(_ key: String) -> String {
        var result = ""
        var previousIsLower = false
        for character in key {
            if character.isUppercase && previousIsLower { result += " " + character.lowercased() } else { result.append(character) }
            previousIsLower = character.isLowercase
        }
        return result
    }

    private final class Reader: NSObject, XMLParserDelegate {
        private static let cameraRaw = "http://ns.adobe.com/camera-raw-settings/1.0/"
        var settings: [String: String] = [:]
        var lists: [String: [String]] = [:]
        var name: String?
        var group: String?
        var hasLook = false
        var hasMasks = false
        var lookName: String?

        private var prefixes: Set<String> = ["crs"]
        private var path: [String] = []
        private var text = ""

        func parser(_ parser: XMLParser, didStartMappingPrefix prefix: String, toURI uri: String) {
            if uri == Self.cameraRaw { prefixes.insert(prefix) }
        }

        func parser(_ parser: XMLParser, didStartElement element: String, namespaceURI: String?,
                    qualifiedName: String?, attributes: [String: String] = [:]) {
            path.append(namespaceURI == Self.cameraRaw ? element : "")
            text = ""
            let outer = path.filter { !$0.isEmpty }
            if outer.contains("Look") {
                hasLook = true
                for (key, value) in attributes where key.hasSuffix(":Name") && lookName == nil { lookName = value }
                return
            }
            if outer.contains(where: { $0.hasPrefix("MaskGroup") || $0.hasSuffix("BasedCorrections") }) {
                if outer.count > 1 || !attributes.isEmpty { hasMasks = true }
                return
            }
            guard outer.isEmpty else { return }
            for (key, value) in attributes {
                let parts = key.split(separator: ":", maxSplits: 1)
                if parts.count == 2, prefixes.contains(String(parts[0])) { settings[String(parts[1])] = value }
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }

        func parser(_ parser: XMLParser, didEndElement element: String, namespaceURI: String?, qualifiedName: String?) {
            defer {
                path.removeLast()
                text = ""
            }
            let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
            let outer = path.filter { !$0.isEmpty }
            guard !value.isEmpty, let first = outer.first, outer.count == 1 else { return }
            if first == "Look" || first.hasPrefix("MaskGroup") || first.hasSuffix("BasedCorrections") { return }
            if element == "li" {
                switch first {
                case "Name": name = value
                case "Group": group = value
                default: lists[first, default: []].append(value)
                }
            } else if path.last == first {
                settings[first] = value
            }
        }
    }
}
