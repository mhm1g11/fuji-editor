/// One slider. Names are stored in edits and presets, so they must never change.
/// Every parameter is neutral at 0. To add one, add a case here and use it in RenderEngine.
public enum Parameter: String, CaseIterable, Codable, Sendable, Identifiable {
    // These twelve also work inside a mask. RenderEngine relies on their order.
    case exposure, contrast, highlights, shadows, whites, blacks
    case temperature, tint, saturation, vibrance, clarity, dehaze

    case sharpening, noiseReduction, grain, grainSize, vignette

    case hueRed, hueOrange, hueYellow, hueGreen, hueAqua, hueBlue, huePurple, hueMagenta
    case saturationRed, saturationOrange, saturationYellow, saturationGreen
    case saturationAqua, saturationBlue, saturationPurple, saturationMagenta
    case luminanceRed, luminanceOrange, luminanceYellow, luminanceGreen
    case luminanceAqua, luminanceBlue, luminancePurple, luminanceMagenta

    case shadowTintHue, shadowTintAmount, midtoneTintHue, midtoneTintAmount, highlightTintHue, highlightTintAmount

    public var id: String { rawValue }

    public static let local: [Parameter] = [.exposure, .contrast, .highlights, .shadows, .whites, .blacks,
                                            .temperature, .tint, .saturation, .vibrance, .clarity, .dehaze]

    public var range: ClosedRange<Double> {
        switch self {
        case .exposure: -5...5
        case .shadowTintHue, .midtoneTintHue, .highlightTintHue: 0...360
        case .sharpening, .noiseReduction, .grain, .grainSize,
             .shadowTintAmount, .midtoneTintAmount, .highlightTintAmount: 0...100
        default: -100...100
        }
    }

    public var title: String {
        switch self {
        case .noiseReduction: "Noise reduction"
        case .grainSize: "Grain size"
        case .shadowTintHue: "Shadow hue"
        case .shadowTintAmount: "Shadow tint"
        case .midtoneTintHue: "Midtone hue"
        case .midtoneTintAmount: "Midtone tint"
        case .highlightTintHue: "Highlight hue"
        case .highlightTintAmount: "Highlight tint"
        default:
            if let color = mixerColor { color.rawValue.capitalized } else { rawValue.capitalized }
        }
    }

    private var mixerColor: MixerColor? {
        MixerColor.allCases.first { [$0.hue, $0.saturation, $0.luminance].contains(self) }
    }
}

/// The eight colours of the colour mixer, in hue order.
public enum MixerColor: String, CaseIterable, Sendable, Identifiable {
    case red, orange, yellow, green, aqua, blue, purple, magenta
    public var id: String { rawValue }
    public var hue: Parameter { Parameter(rawValue: "hue" + rawValue.capitalized)! }
    public var saturation: Parameter { Parameter(rawValue: "saturation" + rawValue.capitalized)! }
    public var luminance: Parameter { Parameter(rawValue: "luminance" + rawValue.capitalized)! }
}

/// Parameter values. In an edit, a missing value is 0. In a preset, it means "leave as it is".
public struct ParameterValues: Equatable, Sendable, ExpressibleByDictionaryLiteral {
    public var stored: [Parameter: Double]

    public init(_ stored: [Parameter: Double] = [:]) { self.stored = stored }
    public init(dictionaryLiteral elements: (Parameter, Double)...) {
        stored = Dictionary(elements, uniquingKeysWith: { $1 })
    }

    /// Setting 0 removes the value, so that an untouched edit and a reset edit are equal.
    public subscript(_ parameter: Parameter) -> Double {
        get { stored[parameter] ?? 0 }
        set {
            let value = min(max(newValue, parameter.range.lowerBound), parameter.range.upperBound)
            stored[parameter] = value == 0 ? nil : value
        }
    }
}

extension ParameterValues: Codable {
    public init(from decoder: any Decoder) throws {
        // Names from a newer version of the app are skipped.
        let raw = try decoder.singleValueContainer().decode([String: Double].self)
        stored = [:]
        for (name, value) in raw where value.isFinite {
            guard let parameter = Parameter(rawValue: name) else { continue }
            stored[parameter] = min(max(value, parameter.range.lowerBound), parameter.range.upperBound)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(Dictionary(uniqueKeysWithValues: stored.map { ($0.key.rawValue, $0.value) }))
    }
}
