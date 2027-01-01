import CLook
import CoreGraphics
import EditModel
import Foundation
import Metal
import simd

/// The colour and tone of the camera's own JPEG, measured on one photo.
public struct CameraLook: @unchecked Sendable {
    var values = look_camera()
    /// False when the photo had no usable JPEG, so that the default curve is used.
    public var isFitted: Bool { values.is_fitted != 0 }

    /// `pixels` is a small copy of the decode, linear RGBA.
    init(pixels: [SIMD4<Float>], width: Int, height: Int, camera: CGImage?) {
        let jpeg = camera.flatMap(Self.linear)
        pixels.withUnsafeBytes { p in
            let sensor = p.bindMemory(to: Float.self).baseAddress!
            if let jpeg {
                look_fit(sensor, Int32(width), Int32(height), jpeg.pixels, Int32(jpeg.width), Int32(jpeg.height), &values)
            } else {
                look_fit(sensor, Int32(width), Int32(height), nil, 0, 0, &values)
            }
        }
    }

    /// A small copy in linear Rec.2020, because the fit only needs average colours.
    private static func linear(_ image: CGImage) -> (pixels: [Float], width: Int, height: Int)? {
        let scale = min(1, 768 / Double(max(image.width, image.height)))
        let w = max(1, Int((Double(image.width) * scale).rounded())), h = max(1, Int((Double(image.height) * scale).rounded()))
        let info = CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.floatComponents.rawValue
            | CGBitmapInfo.byteOrder32Little.rawValue
        guard let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 32, bytesPerRow: w * 16,
                                      space: CGColorSpace(name: CGColorSpace.extendedLinearITUR_2020)!, bitmapInfo: info)
        else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let data = context.data else { return nil }
        let values = UnsafeBufferPointer(start: data.assumingMemoryBound(to: Float.self), count: w * h * 4)
        return (Array(values), w, h)
    }
}

/// A decoded photo with what the edit needs to know about it.
public final class PreparedImage: @unchecked Sendable {
    public let texture: MTLTexture
    public let look: CameraLook
    /// Pixels of the texture for each pixel of the sensor, along an edge.
    let scale: Double
    let cameraTable: MTLBuffer

    /// A small copy with the colours of the camera, and without them for a linear picture.
    private let small: [SIMD4<Float>], linearSmall: [SIMD4<Float>]
    private let width: Int, height: Int
    private let lock = NSLock()
    private var maps: [(key: MapKey, value: Maps)] = []
    private var tables: [(key: [Double], value: Tables)] = []

    struct Maps {
        let tone: MTLTexture, detail: MTLTexture
        let whiteBalance: simd_float3x3
        let range: look_range
    }
    private struct MapKey: Equatable {
        var temperature, tint: Double
        var isLinear: Bool
    }
    struct Tables {
        let buffer: MTLBuffer
        let facts: look_facts
    }

    init(texture: MTLTexture, small: [SIMD4<Float>], width: Int, height: Int, look: CameraLook, scale: Double) throws {
        self.texture = texture
        self.look = look
        self.scale = scale
        self.width = width
        self.height = height
        linearSmall = small
        var copy = small, values = look.values
        copy.withUnsafeMutableBytes { look_apply(&values, $0.bindMemory(to: Float.self).baseAddress!, Int32(width * height)) }
        self.small = copy
        let length = MemoryLayout.size(ofValue: values.table)
        guard let table = withUnsafeBytes(of: &values.table, {
            texture.device.makeBuffer(bytes: $0.baseAddress!, length: length, options: .storageModeShared)
        }) else { throw RenderError.failed("Not enough memory.") }
        cameraTable = table
    }

    /// Local brightness. It depends on the white balance, so the last few are kept.
    func maps(for settings: EditSettings) throws -> Maps {
        let key = MapKey(temperature: settings.values[.temperature], tint: settings.values[.tint],
                         isLinear: settings.toneCurve == .linear)
        lock.lock()
        defer { lock.unlock() }
        if let found = maps.first(where: { $0.key == key }) { return found.value }
        var white = [Float](repeating: 0, count: 9), range = look_range()
        look_white_balance(Float(key.temperature), Float(key.tint), &white)
        var tone = [Float](repeating: 0, count: width * height * 4), detail = tone
        (key.isLinear ? linearSmall : small).withUnsafeBytes {
            look_maps($0.bindMemory(to: Float.self).baseAddress!, white, Int32(width), Int32(height), &tone, &detail, &range)
        }
        let value = Maps(tone: try makeMap(tone), detail: try makeMap(detail),
                         whiteBalance: simd_float3x3(values: white), range: range)
        if maps.count > 2 { maps.removeFirst() }
        maps.append((key, value))
        return value
    }

    private func makeMap(_ values: [Float]) throws -> MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba16Float, width: width, height: height, mipmapped: false)
        descriptor.usage = .shaderRead
        descriptor.storageMode = .shared
        guard let texture = self.texture.device.makeTexture(descriptor: descriptor) else {
            throw RenderError.failed("Not enough memory.")
        }
        let half = values.map { Float16($0) }
        half.withUnsafeBytes {
            texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0,
                            withBytes: $0.baseAddress!, bytesPerRow: width * 8)
        }
        return texture
    }

    private static let calibration: [Parameter] = [.calibrationRedHue, .calibrationRedSaturation, .calibrationGreenHue,
                                                   .calibrationGreenSaturation, .calibrationBlueHue, .calibrationBlueSaturation]
    private static let regions: [Parameter] = [.curveShadows, .curveDarks, .curveLights, .curveHighlights]
    private static let wheels: [Parameter] = [.shadowTintHue, .shadowTintAmount, .midtoneTintHue, .midtoneTintAmount,
                                              .highlightTintHue, .highlightTintAmount]

    /// Curves, mixer and the rest of what the shader looks up. The last few are kept for dragging and thumbnails.
    func tables(for settings: EditSettings) throws -> Tables {
        let v = settings.values
        let light = [v[.contrast], v[.whites], v[.blacks]]
        let mixer = MixerColor.allCases.flatMap { [v[$0.hue], v[$0.saturation], v[$0.luminance]] }
        let calibration = Self.calibration.map { v[$0] }, regions = Self.regions.map { v[$0] }, wheels = Self.wheels.map { v[$0] }
        let points = CurveChannel.allCases.map { settings.curves[$0].flatMap { [$0.x, $0.y] } }
        let key = light + mixer + calibration + regions + wheels + points.flatMap { [Double($0.count)] + $0 }
        lock.lock()
        defer { lock.unlock() }
        if let found = tables.first(where: { $0.key == key }) { return found.value }

        var s = look_settings(), facts = look_facts(), camera = look.values
        s.contrast = Float(light[0])
        s.whites = Float(light[1])
        s.blacks = Float(light[2])
        func copy<T>(_ values: [Double], to tuple: inout T) {
            withUnsafeMutableBytes(of: &tuple) { target in
                let floats = target.bindMemory(to: Float.self)
                for (i, value) in values.enumerated() { floats[i] = Float(value) }
            }
        }
        copy(mixer, to: &s.mixer)
        copy(calibration, to: &s.calibration)
        copy(regions, to: &s.regions)
        copy(wheels, to: &s.grading)
        guard let buffer = texture.device.makeBuffer(length: Int(LOOK_TABLE_COUNT) * 4, options: .storageModeShared) else {
            throw RenderError.failed("Not enough memory.")
        }
        points[0].withUnsafeBufferPointer { all in
            points[1].withUnsafeBufferPointer { red in
                points[2].withUnsafeBufferPointer { green in
                    points[3].withUnsafeBufferPointer { blue in
                        s.curves = (all.baseAddress, red.baseAddress, green.baseAddress, blue.baseAddress)
                        s.curve_counts = (Int32(all.count / 2), Int32(red.count / 2), Int32(green.count / 2), Int32(blue.count / 2))
                        look_tables(&camera, &s, buffer.contents().assumingMemoryBound(to: Float.self), &facts)
                    }
                }
            }
        }
        let value = Tables(buffer: buffer, facts: facts)
        if tables.count > 7 { tables.removeFirst() }
        tables.append((key, value))
        return value
    }
}

/// Tiles of film grain. Drawing one takes a moment, so the last few are kept.
/// Without grain, the shader gets an empty buffer.
final class GrainTiles: @unchecked Sendable {
    private let lock = NSLock()
    private var none: MTLBuffer?
    private var tiles: [(size: Double, roughness: Double, value: (MTLBuffer, MTLBuffer))] = []

    func tile(size: Double, roughness: Double, device: MTLDevice, isNeeded: Bool) throws -> (MTLBuffer, MTLBuffer) {
        lock.lock()
        defer { lock.unlock() }
        if !isNeeded {
            guard let none = none ?? device.makeBuffer(length: 16, options: .storageModeShared) else { throw RenderError.noGPU }
            self.none = none
            return (none, none)
        }
        if let found = tiles.first(where: { $0.size == size && $0.roughness == roughness }) { return found.value }
        let a = Int(LOOK_GRAIN_A), b = Int(LOOK_GRAIN_B)
        guard let first = device.makeBuffer(length: a * a * 4, options: .storageModeShared),
              let second = device.makeBuffer(length: b * b * 4, options: .storageModeShared),
              look_grain(Float(size), Float(roughness), first.contents().assumingMemoryBound(to: Float.self),
                         second.contents().assumingMemoryBound(to: Float.self)) != 0
        else { throw RenderError.failed("Not enough memory.") }
        if tiles.count > 2 { tiles.removeFirst() }
        tiles.append((size, roughness, (first, second)))
        return (first, second)
    }
}
