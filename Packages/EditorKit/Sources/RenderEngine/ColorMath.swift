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

    /// Luminance of linear RGB, the middle row of the matrix to XYZ.
    static func luma(_ toXYZ: simd_float3x3) -> SIMD3<Float> { SIMD3(toXYZ[0].y, toXYZ[1].y, toXYZ[2].y) }
}

extension simd_float3x3 {
    /// From nine values, row by row.
    init(values v: [Float]) {
        self.init(rows: [SIMD3(v[0], v[1], v[2]), SIMD3(v[3], v[4], v[5]), SIMD3(v[6], v[7], v[8])])
    }

    init(tuple: (Float, Float, Float, Float, Float, Float, Float, Float, Float)) {
        self.init(values: withUnsafeBytes(of: tuple) { Array($0.bindMemory(to: Float.self)) })
    }
}
