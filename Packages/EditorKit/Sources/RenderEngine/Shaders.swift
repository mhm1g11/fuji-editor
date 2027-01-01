/// Compiled when the app starts. Kept as source so that the package builds and tests the
/// same way from Xcode and from the command line.
let shaderSource = """
#include <metal_stdlib>
using namespace metal;

struct Params {
    float3x3 adjust;    // exposure and white balance, in linear Rec.2020
    float3x3 toOutput;  // Rec.2020 to the output primaries
    uint2 offset;       // first source pixel of this tile
    float2 scale;       // source pixels per output pixel
    uint cameraTone;    // 1 for the camera curve, 0 for linear
};

// Straight line through the mid-tones with a soft shoulder that reaches 1 at 4 times white,
// so that recovered highlights roll off instead of clipping.
static float3 shoulder(float3 x) {
    const float start = 0.6, top = 4.0;
    float3 t = clamp((x - start) / (top - start), 0.0, 1.0);
    const float k = (top - start) / (1.0 - start);
    float3 curve = start + (1.0 - start) * (1.0 - pow(1.0 - t, float3(k)));
    return select(x, curve, x > start);
}

// S-curve fitted to the JPEGs of two X-E5 photos at DR100 (ToneTests prints the data).
// It reaches 1 at 4 times white, so that recovered highlights keep some detail.
static float3 sCurve(float3 x) {
    const float contrast = 2.2, middle = 0.2, top = 4.0;
    float3 t = pow(max(x, 0.0) / middle, float3(contrast));
    return min(t / (t + 1.0) * (1.0 + pow(middle / top, contrast)), 1.0);
}

// Works on linear Rec.2020, so that every output space gets the same look. A curve on each
// channel makes dark colours too strong, and one on luminance alone clips bright colours.
// The mix moves from mostly luminance in the shadows to channels in the highlights.
static float3 cameraTone(float3 x) {
    float y = max(dot(x, float3(0.2627, 0.6780, 0.0593)), 1e-5);
    float bright = sCurve(float3(y)).x;
    return mix(x * (bright / y), sCurve(x), max(bright, 0.3));
}

static float3 encode(float3 x) {
    x = clamp(x, 0.0, 1.0);
    return select(1.055 * pow(x, float3(1.0 / 2.4)) - 0.055, 12.92 * x, x <= 0.0031308);
}

kernel void develop(texture2d<float, access::sample> source [[texture(0)]],
                    texture2d<float, access::write> output [[texture(1)]],
                    constant Params &p [[buffer(0)]],
                    uint2 id [[thread_position_in_grid]]) {
    if (id.x >= output.get_width() || id.y >= output.get_height()) return;
    constexpr sampler s(coord::pixel, address::clamp_to_edge, filter::linear);
    float2 position = float2(p.offset) + (float2(id) + 0.5) * p.scale;
    float3 color = p.adjust * source.sample(s, position).rgb;
    color = p.cameraTone ? p.toOutput * cameraTone(color) : shoulder(p.toOutput * color);
    output.write(float4(encode(color), 1.0), id);
}
"""
