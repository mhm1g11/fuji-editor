/// Compiled when the app starts. Kept as source so that the package builds and tests the
/// same way from Xcode and from the command line.
let shaderSource = """
#include <metal_stdlib>
using namespace metal;

// Same layout as Renderer.Params.
struct Params {
    float3x3 toOutput;    // linear Rec.2020 to the output primaries
    float3x3 toCone;      // linear Rec.2020 to the cone space for white balance
    float3x3 fromCone;
    float3x3 toLMS;       // linear Rec.2020 to the cone space of Oklab
    float3x3 fromLMS;
    float4 airlight;      // colour of haze in the source
    float4 grade[3];      // xy: tint of shadows, midtones and highlights
    float2 origin;        // source position, 0 to 1, of the top left of the cropped photo
    float2 axisX;         // and the way to its right edge
    float2 axisY;         // and the way to its bottom edge
    float2 frame;         // size of the whole cropped photo in output pixels
    float2 offset;        // where this output starts within that frame
    float pixelScale;     // source pixels per output pixel
    float sharpening;
    float noiseReduction;
    float grain;
    float grainSize;
    float vignette;
    uint cameraTone;      // 1 for the camera curve, 0 for linear
    uint hasCurves;
    uint hasMixer;
    uint maskCount;
    int overlay;          // index of the mask to show in red, or -1
};

constant int MARGIN = 3;          // extra pixels around a tile, for filters
constant int LOCAL_COUNT = 12;    // Parameter.local
constant int MASK_STRIDE = 16;    // its values, then visible and inverted
constant float3 LUMA = float3(0.2627, 0.6780, 0.0593);
constexpr sampler smooth(coord::normalized, address::clamp_to_edge, filter::linear);

static float luminance(float3 c) { return dot(c, LUMA); }
static float logLight(float3 c) { return log2(max(luminance(c), 0.00006)); }

// MARK: Preparation, once per photo

// A small copy for the maps of local brightness and haze.
kernel void shrink(texture2d<float, access::sample> source [[texture(0)]],
                   texture2d<float, access::write> output [[texture(1)]],
                   uint2 id [[thread_position_in_grid]]) {
    if (id.x >= output.get_width() || id.y >= output.get_height()) return;
    float2 size = float2(output.get_width(), output.get_height());
    float3 sum = 0;
    for (int y = 0; y < 8; y++)
        for (int x = 0; x < 8; x++)
            sum += source.sample(smooth, (float2(id) + (float2(x, y) + 0.5) / 8.0) / size).rgb;
    output.write(float4(sum / 64.0, 1), id);
}

// MARK: Crop, rotation and size

// Every later step works at output size, so the preview shows what the export gives.
kernel void resample(texture2d<float, access::sample> source [[texture(0)]],
                     texture2d<float, access::write> tile [[texture(1)]],
                     constant Params &p [[buffer(0)]],
                     uint2 id [[thread_position_in_grid]]) {
    if (id.x >= tile.get_width() || id.y >= tile.get_height()) return;
    float2 corner = p.offset + float2(id) - float(MARGIN);
    float2 centre = (corner + 0.5) / p.frame;
    // Each sample reads 2 by 2 source pixels, and all of them together cover the output pixel.
    int n = clamp(int(ceil(p.pixelScale)), 1, 8);
    float3 sum = 0;
    for (int y = 0; y < n; y++)
        for (int x = 0; x < n; x++) {
            float2 uv = (corner + (float2(x, y) + 0.5) / float(n)) / p.frame;
            sum += source.sample(smooth, p.origin + uv.x * p.axisX + uv.y * p.axisY).rgb;
        }
    float2 s = p.origin + centre.x * p.axisX + centre.y * p.axisY;
    bool inside = all(centre >= 0.0) && all(centre <= 1.0) && all(s >= -0.0001) && all(s <= 1.0001);
    tile.write(float4(sum / float(n * n), inside ? 1.0 : 0.0), id);
}

// MARK: Tone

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
    float y = max(luminance(x), 1e-5);
    float bright = sCurve(float3(y)).x;
    float3 color = mix(x * (bright / y), sCurve(x), max(bright, 0.3));
    return mix(float3(luminance(color)), color, 0.85);  // the camera's colours are calmer
}

static float3 encodeSRGB(float3 x) {
    x = clamp(x, 0.0, 1.0);
    return select(1.055 * pow(x, float3(1.0 / 2.4)) - 0.055, 12.92 * x, x <= 0.0031308);
}
static float3 decodeSRGB(float3 x) {
    return select(pow((x + 0.055) / 1.055, float3(2.4)), x / 12.92, x <= 0.04045);
}

// MARK: Colour

static float3 toOklab(float3 rgb, constant Params &p) {
    float3 lms = p.toLMS * rgb;
    lms = sign(lms) * pow(abs(lms), float3(1.0 / 3.0));
    return float3(0.2104542553 * lms.x + 0.7936177850 * lms.y - 0.0040720468 * lms.z,
                  1.9779984951 * lms.x - 2.4285922050 * lms.y + 0.4505937099 * lms.z,
                  0.0259040371 * lms.x + 0.7827717662 * lms.y - 0.8086757660 * lms.z);
}
static float3 fromOklab(float3 lab, constant Params &p) {
    float3 lms = float3(lab.x + 0.3963377774 * lab.y + 0.2158037573 * lab.z,
                        lab.x - 0.1055613458 * lab.y - 0.0638541728 * lab.z,
                        lab.x - 0.0894841775 * lab.y - 1.2914855480 * lab.z);
    return p.fromLMS * (lms * lms * lms);
}

// Hue, saturation and luminance shift at one hue, blended between the two nearest colours.
static float3 mixerShift(float hue, constant float4 *bands) {
    const float centres[9] = {29, 57, 108, 143, 195, 258, 298, 330, 389};
    if (hue < centres[0]) hue += 360.0;
    for (int i = 0; i < 8; i++) {
        if (hue <= centres[i + 1]) {
            float t = smoothstep(centres[i], centres[i + 1], hue);
            return mix(bands[i].xyz, bands[(i + 1) % 8].xyz, t);
        }
    }
    return bands[0].xyz;
}

// MARK: Grain

static float hash(float2 p) {
    float3 q = fract(float3(p.xyx) * 0.1031);
    q += dot(q, q.yzx + 33.33);
    return fract((q.x + q.y) * q.z);
}
static float valueNoise(float2 p) {
    float2 i = floor(p), f = fract(p);
    f = f * f * (3.0 - 2.0 * f);
    return mix(mix(hash(i), hash(i + float2(1, 0)), f.x),
               mix(hash(i + float2(0, 1)), hash(i + float2(1, 1)), f.x), f.y) * 2.0 - 1.0;
}

// MARK: Noise and sharpness

static float3 detail(texture2d<float, access::read> tile, uint2 at, constant Params &p) {
    float3 centre = tile.read(at).rgb;
    if (p.noiseReduction <= 0.0 && p.sharpening <= 0.0) return centre;
    float3 root = sqrt(max(centre, 0.0));
    float y = luminance(root);
    float3 result = centre;

    if (p.noiseReduction > 0.0) {
        // Square roots make noise about equal in dark and bright parts.
        float range = 0.01 + 0.07 * p.noiseReduction;
        float lumaSum = 0, lumaWeight = 0, colorWeight = 0;
        float3 colorSum = 0;
        for (int j = -MARGIN; j <= MARGIN; j++)
            for (int i = -MARGIN; i <= MARGIN; i++) {
                float3 n = sqrt(max(tile.read(uint2(int2(at) + int2(i, j))).rgb, 0.0));
                float ny = luminance(n), d = ny - y;
                float near = exp(-float(i * i + j * j) / 6.0);
                float w = near * exp(-d * d / (2.0 * range * range));
                float c = near * exp(-d * d / (18.0 * range * range));
                lumaSum += w * ny; lumaWeight += w;
                colorSum += c * (n - ny); colorWeight += c;
            }
        float smoothY = mix(y, lumaSum / lumaWeight, 0.8 * min(1.0, p.noiseReduction * 2.0));
        float3 smoothC = mix(root - y, colorSum / colorWeight, min(1.0, p.noiseReduction * 3.0));
        float3 clean = max(smoothY + smoothC, 0.0);
        result = clean * clean;
    }
    if (p.sharpening > 0.0) {
        float blur = 0;
        for (int j = -1; j <= 1; j++)
            for (int i = -1; i <= 1; i++) {
                float3 n = sqrt(max(tile.read(uint2(int2(at) + int2(i, j))).rgb, 0.0));
                blur += luminance(n) * (i == 0 ? 0.5 : 0.25) * (j == 0 ? 0.5 : 0.25);
            }
        float gain = clamp(1.0 + 2.0 * p.sharpening * (y - blur) / max(y, 0.05), 0.6, 1.6);
        result *= gain * gain;
    }
    return result;
}

// MARK: The edit

kernel void develop(texture2d<float, access::read> tile [[texture(0)]],
                    texture2d<float, access::write> output [[texture(1)]],
                    texture2d<float, access::sample> maps [[texture(2)]],
                    texture2d_array<float, access::sample> masks [[texture(3)]],
                    constant Params &p [[buffer(0)]],
                    constant float *global [[buffer(1)]],
                    constant float *local [[buffer(2)]],
                    constant float4 *mixer [[buffer(3)]],
                    constant float4 *curves [[buffer(4)]],
                    uint2 id [[thread_position_in_grid]]) {
    if (id.x >= output.get_width() || id.y >= output.get_height()) return;
    uint2 at = id + uint(MARGIN);
    if (tile.read(at).a < 0.5) { output.write(float4(0, 0, 0, 1), id); return; }

    float2 uv = (p.offset + float2(id) + 0.5) / p.frame;
    float2 position = p.origin + uv.x * p.axisX + uv.y * p.axisY;
    float3 color = detail(tile, at, p);

    // Global values plus what each mask adds here.
    float v[LOCAL_COUNT];
    for (int k = 0; k < LOCAL_COUNT; k++) v[k] = global[k];
    float shown = 0;
    for (uint m = 0; m < p.maskCount; m++) {
        constant float *row = local + m * uint(MASK_STRIDE);
        float amount = masks.sample(smooth, position, m).r;
        if (row[LOCAL_COUNT + 1] > 0.5) amount = 1.0 - amount;
        if (int(m) == p.overlay) shown = amount;
        amount *= row[LOCAL_COUNT];
        for (int k = 0; k < LOCAL_COUNT; k++) v[k] += amount * row[k];
    }
    const float exposure = v[0], contrast = v[1], highlights = v[2], shadows = v[3], whites = v[4], blacks = v[5];
    const float temperature = v[6], tint = v[7], saturation = v[8], vibrance = v[9], clarity = v[10], dehaze = v[11];

    // Local brightness follows large areas but keeps to edges. x and y hold a line through log light.
    float4 map = maps.sample(smooth, position);
    float sourceLight = logLight(color);
    float fine = sourceLight - (map.x * sourceLight + map.y);

    if (dehaze > 0.0) {
        float3 air = p.airlight.rgb * (0.9 * min(dehaze, 1.0) * map.z);
        color = (color - air) / max(1.0 - 0.9 * min(dehaze, 1.0) * map.z, 0.2);
    } else if (dehaze < 0.0) {
        color = mix(color, p.airlight.rgb * 0.6, 0.5 * min(-dehaze, 1.0));
    }

    // White balance holds the luminance of white.
    float3 cone = float3(exp(0.16 * temperature + 0.05 * tint), exp(-0.12 * tint),
                         exp(-0.45 * temperature + 0.05 * tint));
    float3 white = p.fromCone * (cone * (p.toCone * float3(1.0)));
    color = p.fromCone * (cone / luminance(white) * (p.toCone * color));

    // Brightness, in stops above and below a middle that the camera curve shows as mid-grey.
    // The ramps are wide enough to keep darker parts darker at every setting.
    const float middle = -3.3;
    float light = logLight(color) + exposure - middle;
    float area = light - fine;
    float stops = exposure;
    stops += 1.8 * clamp(highlights, -1.0, 1.0) * smoothstep(0.0, 4.0, area);
    stops += 1.8 * clamp(shadows, -1.0, 1.0) * (1.0 - smoothstep(-4.0, 0.5, area));
    stops += 0.8 * clamp(whites, -1.0, 1.0) * smoothstep(1.0, 5.0, light);
    stops += 1.1 * clamp(blacks, -1.0, 1.0) * (1.0 - smoothstep(-6.0, -1.5, light));
    stops += light * (exp2(0.6 * clamp(contrast, -1.5, 1.5)) - 1.0);
    stops += clamp(clarity, -1.0, 1.0) * clamp(fine, -1.5, 1.5) * 0.9 * smoothstep(-7.0, -3.5, light);
    float2 edge = (uv - 0.5) * 2.0;
    stops += 2.0 * p.vignette * smoothstep(0.3, 1.0, length(edge) / 1.4142);
    color *= exp2(stops);

    color = p.cameraTone ? cameraTone(color) : color;
    if (p.hasCurves) {
        float3 x = encodeSRGB(color) * 255.0;
        uint3 i = uint3(min(x, 254.0));
        float3 t = x - float3(i);
        color = decodeSRGB(float3(mix(curves[i.x].r, curves[i.x + 1].r, t.x),
                                  mix(curves[i.y].g, curves[i.y + 1].g, t.y),
                                  mix(curves[i.z].b, curves[i.z + 1].b, t.z)));
    }

    if (saturation != 0.0 || vibrance != 0.0 || p.hasMixer) {
        float3 lab = toOklab(color, p);
        float chroma = length(lab.yz);
        float hue = atan2(lab.z, lab.y) * 57.29578;
        if (hue < 0.0) hue += 360.0;
        float strength = 1.0;
        if (p.hasMixer) {
            float3 shift = mixerShift(hue, mixer) * smoothstep(0.005, 0.05, chroma);
            hue += 30.0 * shift.x;
            strength *= 1.0 + shift.y;
            lab.x *= 1.0 + 0.35 * shift.z * smoothstep(0.0, 0.15, chroma);
        }
        strength *= max(0.0, 1.0 + saturation);
        // Vibrance acts most on weak colours.
        strength *= max(0.0, 1.0 + vibrance * (1.0 - smoothstep(0.0, 0.25, chroma)));
        float2 direction = float2(cos(hue / 57.29578), sin(hue / 57.29578));
        lab.yz = direction * chroma * strength;
        float dark = 1.0 - smoothstep(0.25, 0.55, lab.x), bright = smoothstep(0.55, 0.85, lab.x);
        float inBlack = smoothstep(0.0, 0.2, lab.x), inWhite = 1.0 - smoothstep(0.9, 1.0, lab.x);
        lab.yz += (p.grade[0].xy * dark + p.grade[1].xy * (1.0 - dark - bright) + p.grade[2].xy * bright) * inBlack * inWhite;
        color = fromOklab(lab, p);
    }

    color = p.toOutput * color;
    if (!p.cameraTone) color = shoulder(color);
    color = encodeSRGB(color);

    if (p.grain > 0.0) {
        // The grain is tied to the photo, so its size does not depend on the export size.
        float cells = mix(2200.0, 700.0, p.grainSize);
        float2 g = (p.offset + float2(id) + 0.5) / max(p.frame.x, p.frame.y) * cells;
        float noise = 0.65 * valueNoise(g) + 0.35 * valueNoise(g * 2.1 + 17.0);
        float y = dot(color, float3(0.25, 0.65, 0.1));
        color = clamp(color + 0.16 * p.grain * noise * (0.25 + 3.0 * y * (1.0 - y)), 0.0, 1.0);
    }
    if (p.overlay >= 0) color = mix(color, float3(1.0, 0.1, 0.1), 0.55 * shown);
    output.write(float4(color, 1.0), id);
}

// MARK: Brush

struct Brush {
    int2 first;       // top left pixel of the area to work on
    float radius;     // pixels
    float hardness;
    float flow;
    float opacity;
    uint erases;
    uint count;
};

kernel void clearMask(texture2d<float, access::write> texture [[texture(0)]], uint2 id [[thread_position_in_grid]]) {
    if (id.x < texture.get_width() && id.y < texture.get_height()) texture.write(float4(0), id);
}

// Adds dabs to the stroke. Flow builds up where dabs overlap.
kernel void paintDabs(texture2d<float, access::read_write> stroke [[texture(0)]],
                      constant Brush &b [[buffer(0)]],
                      constant float2 *dabs [[buffer(1)]],
                      uint2 id [[thread_position_in_grid]]) {
    int2 at = b.first + int2(id);
    if (any(at < 0) || at.x >= int(stroke.get_width()) || at.y >= int(stroke.get_height())) return;
    float value = stroke.read(uint2(at)).r;
    float core = min(b.hardness, 0.98) * b.radius;
    for (uint i = 0; i < b.count; i++) {
        float a = b.flow * (1.0 - smoothstep(core, b.radius, distance(float2(at) + 0.5, dabs[i])));
        value += (1.0 - value) * a;
    }
    stroke.write(float4(value), uint2(at));
}

static float applied(float old, float stroke, constant Brush &b) {
    float s = stroke * b.opacity;
    return b.erases ? old * (1.0 - s) : old + (1.0 - old) * s;
}

// Shows the stroke in progress on top of the finished ones.
kernel void showStroke(texture2d<float, access::read> finished [[texture(0)]],
                       texture2d<float, access::read> stroke [[texture(1)]],
                       texture2d_array<float, access::write> masks [[texture(2)]],
                       constant Brush &b [[buffer(0)]],
                       constant uint &slice [[buffer(1)]],
                       uint2 id [[thread_position_in_grid]]) {
    int2 at = b.first + int2(id);
    if (any(at < 0) || at.x >= int(stroke.get_width()) || at.y >= int(stroke.get_height())) return;
    masks.write(float4(applied(finished.read(uint2(at)).r, stroke.read(uint2(at)).r, b)), uint2(at), slice);
}

kernel void finishStroke(texture2d<float, access::read_write> finished [[texture(0)]],
                         texture2d<float, access::read_write> stroke [[texture(1)]],
                         constant Brush &b [[buffer(0)]],
                         uint2 id [[thread_position_in_grid]]) {
    if (id.x >= stroke.get_width() || id.y >= stroke.get_height()) return;
    finished.write(float4(applied(finished.read(id).r, stroke.read(id).r, b)), id);
    stroke.write(float4(0), id);
}
"""
