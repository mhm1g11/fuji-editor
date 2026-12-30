import EditModel
import Foundation
import simd

/// Colour matrices for the shader. All of them work on linear Rec.2020 with a D65 white.
enum ColorMath {
    static let rec2020ToXYZ = simd_float3x3(rows: [
        SIMD3(0.6369580, 0.1446169, 0.1688810),
        SIMD3(0.2627002, 0.6779981, 0.0593017),
        SIMD3(0.0000000, 0.0280727, 1.0609851),
    ])
    static let sRGBToXYZ = simd_float3x3(rows: [
        SIMD3(0.4123908, 0.3575843, 0.1804808),
        SIMD3(0.2126390, 0.7151687, 0.0721923),
        SIMD3(0.0193308, 0.1191948, 0.9505322),
    ])
    static let p3ToXYZ = simd_float3x3(rows: [
        SIMD3(0.4865709, 0.2656677, 0.1982173),
        SIMD3(0.2289746, 0.6917385, 0.0792869),
        SIMD3(0.0000000, 0.0451134, 1.0439444),
    ])
    static let bradford = simd_float3x3(rows: [
        SIMD3(0.8951, 0.2664, -0.1614),
        SIMD3(-0.7502, 1.7135, 0.0367),
        SIMD3(0.0389, -0.0685, 1.0296),
    ])

    /// Exposure and white balance as one matrix.
    static func adjustment(_ settings: EditSettings) -> simd_float3x3 {
        let gain = Float(exp2(settings.exposure))
        guard settings.temperature != 0 || settings.tint != 0 else {
            return simd_float3x3(diagonal: SIMD3(repeating: gain))
        }
        // Neutral stays bright: only the ratio between the channels of the cone space changes.
        // 100 units of temperature move by about 1.3 times in the short-wave channel.
        let t = Float(settings.temperature) / 100, m = Float(settings.tint) / 100
        var cone = SIMD3<Float>(exp(0.16 * t + 0.05 * m), exp(-0.12 * m), exp(-0.45 * t + 0.05 * m))
        let toCone = bradford * rec2020ToXYZ
        let white = toCone * SIMD3<Float>(1, 1, 1)
        // Hold the luminance of white constant.
        let shifted = bradford.inverse * (white * cone)
        cone /= shifted.y
        return toCone.inverse * simd_float3x3(diagonal: cone) * toCone * simd_float3x3(diagonal: SIMD3(repeating: gain))
    }
}
