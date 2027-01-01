import simd

/// Colour matrices for the shader. The working space is linear Rec.2020 with a D65 white.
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
    /// First step of Oklab.
    static let xyzToLMS = simd_float3x3(rows: [
        SIMD3(0.8189330101, 0.3618667424, -0.1288597137),
        SIMD3(0.0329845436, 0.9293118715, 0.0361456387),
        SIMD3(0.0482003018, 0.2643662691, 0.6338517070),
    ])
}
