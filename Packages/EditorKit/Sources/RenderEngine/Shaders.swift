/// Compiled when the app starts. Kept as source so that the package builds and tests the
/// same way from Xcode and from the command line.
/// Most of the edit is ported from the shader of LightCraft 0.24.0 and modified. See THIRD-PARTY-NOTICES.md.
let shaderSource = """
#include <metal_stdlib>
using namespace metal;

// Same layout as Renderer.Params.
struct Params {
    float3x3 toOutput;      // linear Rec.2020 to the output primaries
    float3x3 cameraMatrix;  // the decode to the colours of the camera's JPEG
    float3x3 whiteBalance;
    float3x3 calibration;
    float3x3 toProPhoto;    // linear Rec.2020 to linear ProPhoto
    float3x3 fromProPhoto;
    float3x3 toLMS;         // linear Rec.2020 to the cone space of Oklab
    float3x3 fromLMS;
    float3x3 toSRGB;
    float4 outputLuma;      // luminance of the output primaries
    float4 sharpenWeights[2];  // seven, across a pixel
    float4 paper;           // white area behind the photo, in output pixels of the frame: first and last corner
    float2 origin;          // source position, 0 to 1, of the top left of the cropped photo
    float2 axisX;           // and the way to its right edge
    float2 axisY;           // and the way to its bottom edge
    float2 frame;           // size of the whole cropped photo in output pixels
    float2 offset;          // where this output starts within that frame
    float2 grainScale;      // grain cells across the whole source
    float2 chromaNeed;
    float2 lightWeight;
    float2 range;           // dark and bright end of the photo, in stops
    float airlight;
    float pixelScale;       // source pixels per output pixel
    float sharpening;
    float sharpenMasking;
    float noiseReduction;
    float texture;
    float shadowTint;
    float skinHue;
    float grain;
    float grainCell;        // grain cells per output pixel
    float vignette;
    uint hasCamera;         // 1 for the look of the camera, 0 for a linear picture
    uint hasCameraTable;
    uint hasChroma;
    uint hasCalibration;
    uint hasMixer;
    uint hasCurves;
    uint wheelCount;
    uint maskCount;
    int overlay;            // index of the mask to show in red, or -1
};

constant int MARGIN = 3;          // extra pixels around a tile, for filters
constant int LOCAL_COUNT = 12;    // Parameter.local
constant int MASK_STRIDE = 16;    // its values, then visible and inverted
constant float3 LUMA = float3(0.2627, 0.6780, 0.0593);
constant float3 PROPHOTO_LUMA = float3(0.2880402, 0.7118741, 0.0000857);
constexpr sampler smooth(coord::normalized, address::clamp_to_edge, filter::linear);

// Places in the table buffer, the same as in look.h.
constant int TONE = 0, TONE_COUNT = 4096;
constant int CHROMA = 4096, CHROMA_COUNT = 8;
constant int LIGHT = 4104, LUT_COUNT = 1024;
constant int MIXER = 6152;
constant int CURVES = 8096;
constant int GRADING = 12192;

static float luminance(float3 c) { return dot(c, LUMA); }
// Stops above and below mid-grey.
static float stops(float3 c) { return log2(max(luminance(c), 1e-7) / 0.18); }
static float highest(float3 c) { return max(c.x, max(c.y, c.z)); }
static float lowest(float3 c) { return min(c.x, min(c.y, c.z)); }

static float3 encodeSRGB(float3 x) {
    return select(1.055 * pow(max(x, 0.0), float3(1.0 / 2.4)) - 0.055, 12.92 * x, x <= 0.0031308);
}
static float3 decodeSRGB(float3 x) {
    return select(pow(max(x + 0.055, 0.0) / 1.055, float3(2.4)), x / 12.92, x <= 0.04045);
}

// Reads a table between two entries. x runs from 0 to 1.
static float lookUp(constant float *table, int count, float x) {
    float f = clamp(x, 0.0, 1.0) * float(count - 1);
    int i = min(int(f), count - 2);
    return mix(table[i], table[i + 1], f - float(i));
}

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

// MARK: Colours of the camera

// Turns and scales colours by hue, saturation and brightness, and keeps their luminance.
static float3 cameraColor(float3 rgb, constant float *table, constant Params &p) {
    float3 c = p.toProPhoto * rgb;
    float high = highest(c), d = high - lowest(c);
    if (!(high > 0.0)) return rgb;
    float hue = 0;
    if (d > 0.0) {
        hue = high == c.x ? (c.y - c.z) / d : high == c.y ? (c.z - c.x) / d + 2.0 : (c.x - c.y) / d + 4.0;
        if (hue < 0.0) hue += 6.0;
    }
    float saturation = d / high;
    float h = hue * 12.0, s = clamp(saturation, 0.0, 1.0) * 4.0, v = encodeSRGB(float3(min(high, 1.0))).x * 4.0;
    int h0 = min(int(h), 71), h1 = (h0 + 1) % 72, s0 = min(int(s), 3), v0 = min(int(v), 3);
    float th = h - float(h0), ts = s - float(s0), tv = v - float(v0);
    float2 change = 0;
    for (int k = 0; k < 8; k++) {
        float w = (k & 1 ? ts : 1.0 - ts) * (k & 2 ? th : 1.0 - th) * (k & 4 ? tv : 1.0 - tv);
        int i = (((v0 + (k >> 2)) * 72 + (k & 2 ? h1 : h0)) * 5 + s0 + (k & 1)) * 2;
        change += w * float2(table[i], table[i + 1]);
    }
    saturation = min(saturation * change.y, max(saturation, 1.0));
    hue = fract((hue + change.x / 60.0) / 6.0) * 6.0;
    float3 wheel = clamp(abs(fract(float3(hue) / 6.0 + float3(1.0, 2.0 / 3.0, 1.0 / 3.0)) * 6.0 - 3.0) - 1.0, 0.0, 1.0);
    float3 result = p.fromProPhoto * (high * (1.0 - saturation * (1.0 - wheel)));
    float before = luminance(rgb), after = luminance(result);
    if (!(before > 0.0) || !(after > 0.0)) return rgb;
    return mix(rgb, result * (before / after), smoothstep(0.15, 0.25, after / before));
}

// MARK: Crop, rotation and size

// Every later step works at output size, so the preview shows what the export gives.
kernel void resample(texture2d<float, access::sample> source [[texture(0)]],
                     texture2d<float, access::write> tile [[texture(1)]],
                     constant Params &p [[buffer(0)]],
                     constant float *cameraTable [[buffer(1)]],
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
    float3 color = p.cameraMatrix * (sum / float(n * n));
    if (p.hasCameraTable) color = cameraColor(color, cameraTable, p);
    color = p.whiteBalance * color;
    tile.write(float4(clamp(color, 0.0, 60000.0), inside ? 1.0 : 0.0), id);
}

// MARK: Tone

// Straight line through the mid-tones with a soft shoulder that reaches 1 at 4 times white. For linear pictures.
static float3 shoulder(float3 x) {
    const float start = 0.6, top = 4.0;
    float3 t = clamp((x - start) / (top - start), 0.0, 1.0);
    const float k = (top - start) / (1.0 - start);
    float3 curve = start + (1.0 - start) * (1.0 - pow(1.0 - t, float3(k)));
    return select(x, curve, x > start);
}

static float cameraTone(float y, constant float *t) {
    if (y <= 0.0) return 0.0;
    float ev = log2(y / 0.18);
    float v = lookUp(t + TONE, TONE_COUNT, (ev + 14.0) / 24.0);
    return ev < -14.0 ? v * (y / (0.18 * exp2(-14.0))) : v;
}

// The largest colour strength up to `fit` with which no channel falls while the light rises.
static float chromaLimit(float fit, float x, float peak, float rise, float fall, constant float *t) {
    float q = fit, previous = 0;
    for (int j = 0; j < CHROMA_COUNT; j++) {
        float at = float(j), k = t[CHROMA + j];
        if (x > at) q = min(q, max(at * k + (x - at) * rise, x * k));
        else if (at < peak) q = min(q, max(at * k + (at - x) * fall, (peak - x) * (at * k) / (peak - at)));
        float d = k - previous;
        if (j > 0 && d > 0.0 && x > at - 1.0) {
            float u = (k + at * d - rise) / (2.0 * d);
            if (u > 0.0 && u < 1.0 && x >= at - u) q = min(q, (at - u) * (k - u * d) + (x - (at - u)) * rise);
        }
        previous = k;
    }
    return q;
}

// Scene light to picture light. The hue stays.
static float3 cameraPicture(float3 c, constant float *t, constant Params &p) {
    float y = luminance(c);
    if (!(y > 1e-9)) return float3(0);
    float o = cameraTone(y, t);
    if (!p.hasChroma) {
        float3 d = c * (o / y);
        float top = highest(d);
        return top > 1.0 ? mix(d, float3(o), clamp((top - 1.0) / max(top - o, 1e-6), 0.0, 1.0)) : d;
    }
    float3 ray = c / y - 1.0, s = p.toSRGB * ray;
    float rise = 1.0 / max(-lowest(s), 1e-9), fall = 1.0 / max(highest(s), 1e-9);
    const float n = float(CHROMA_COUNT - 1);
    float q = o * n * lookUp(t + CHROMA, CHROMA_COUNT, o);
    if (rise < p.chromaNeed.x || fall < p.chromaNeed.y) q = chromaLimit(q, o * n, n, rise, fall, t);
    q = min(q, max(1.0 - o, 0.0) * n / max(highest(ray), 1e-9));
    return o + ray * (q / n);
}

// MARK: Contrast and blacks

static float lightChannel(float x, constant float *table) {
    if (x > 1.0) return x;
    if (x < 0.0) return table[0] + x;
    return lookUp(table, LUT_COUNT, encodeSRGB(float3(x)).x);
}
static float3 lightStep(float3 c, constant float *table, float weight) {
    float y = dot(c, PROPHOTO_LUMA);
    float3 whole = y > 1e-6 && y <= 1.0 ? c * (lightChannel(y, table) / y) : c;
    float3 single = float3(lightChannel(c.x, table), lightChannel(c.y, table), lightChannel(c.z, table));
    return mix(whole, single, weight);
}

// MARK: Curves

// The curve for all channels moves the highest and the lowest one, so that the hue stays. Then each channel has its own.
static float3 applyCurves(float3 rgb, constant float *t, constant Params &p) {
    float3 c = p.toProPhoto * rgb, inside = clamp(c, 0.0, 1.0);
    float high = highest(inside), low = lowest(inside);
    float3 ends = encodeSRGB(float3(high, low, 0.0));
    float top = lookUp(t + CURVES + 3 * LUT_COUNT, LUT_COUNT, ends.x), bottom = lookUp(t + CURVES + 3 * LUT_COUNT, LUT_COUNT, ends.y);
    float3 light = decodeSRGB(float3(top, bottom, 0.0));
    float3 share = high > low ? (inside - low) / (high - low) : float3(1.0);
    float3 x = encodeSRGB(clamp(light.y + (light.x - light.y) * share, 0.0, 1.0));
    float3 y = float3(lookUp(t + CURVES, LUT_COUNT, x.x), lookUp(t + CURVES + LUT_COUNT, LUT_COUNT, x.y),
                      lookUp(t + CURVES + 2 * LUT_COUNT, LUT_COUNT, x.z));
    return p.fromProPhoto * (decodeSRGB(clamp(y, 0.0, 1.0)) + max(c - 1.0, 0.0) + min(c, 0.0));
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
static float hueOf(float3 lab) { return lab.y == 0.0 && lab.z == 0.0 ? 0.0 : atan2(lab.z, lab.y); }
// The short way round between two hues.
static float turn(float a) { return (fract(a / 6.2831853 + 0.5) - 0.5) * 6.2831853; }

// Between which two of three keys x lies.
static float3 between(float3 keys, float x) {
    if (x <= keys.x) return float3(0, 0, 0);
    if (x <= keys.y) return float3(0, 1, (x - keys.x) / (keys.y - keys.x));
    if (x <= keys.z) return float3(1, 2, (x - keys.y) / (keys.z - keys.y));
    return float3(2, 2, 0);
}

static float3 applyMixer(float3 rgb, constant float *t, constant Params &p) {
    const float3 chromaKeys[3] = {float3(0.07, 0.13, 0.19), float3(0.045, 0.09, 0.14), float3(0.025, 0.05, 0.09)};
    float3 lab = toOklab(rgb, p);
    float chroma = length(lab.yz), hue = hueOf(lab);
    float bin = fract(hue / 6.2831853) * 72.0;
    int b0 = int(bin) % 72, b1 = (b0 + 1) % 72;
    float3 l = between(float3(0.55, 0.78, 0.92), lab.x), change = 0;
    for (int j = 0; j < 2; j++) {
        int level = int(j == 0 ? l.x : l.y);
        float3 keys = chromaKeys[level], c = between(keys, chroma), v = 0;
        for (int k = 0; k < 3; k++) {
            constant float *low = t + MIXER + ((level * 3 + int(c.x)) * 3 + k) * 72;
            constant float *high = t + MIXER + ((level * 3 + int(c.y)) * 3 + k) * 72;
            v[k] = mix(mix(low[b0], low[b1], fract(bin)), mix(high[b0], high[b1], fract(bin)), c.z);
        }
        if (chroma < keys.x) v.z *= chroma / keys.x;
        change += v * (j == 0 ? 1.0 - l.z : l.z);
    }
    hue += change.x;
    chroma *= change.y;
    return fromOklab(float3(max(lab.x + change.z, 0.0), chroma * cos(hue), chroma * sin(hue)), p);
}

static float3 applyGrading(float3 lab, constant float *t, constant Params &p) {
    float chroma = length(lab.yz), hue = hueOf(lab);
    float3 result = lab;
    for (uint k = 0; k < p.wheelCount; k++) {
        constant float *w = t + GRADING + k * 85;
        float amount = lookUp(w + 2, 65, lab.x);
        // Colours that already point the same way change less.
        float at = clamp(abs(turn(hue - atan2(w[1], w[0]))) * 57.29578 / 30.0 - 0.5, 0.0, 5.0) / 5.0;
        float3 d = float3(lookUp(w + 67, 6, at), lookUp(w + 73, 6, at), lookUp(w + 79, 6, at));
        float damping = chroma <= 0.04 ? mix(1.0, d.x, chroma / 0.04)
            : chroma <= 0.08 ? mix(d.x, d.y, (chroma - 0.04) / 0.04) : mix(d.y, d.z, min((chroma - 0.08) / 0.04, 1.0));
        result.yz += amount * damping * float2(w[0], w[1]);
    }
    return result;
}

// Moves colours that the output cannot show towards grey of the same luminance.
static float3 intoGamut(float3 c, float3 luma) {
    float y = clamp(dot(c, luma), 0.0, 1.0), scale = 1.0;
    for (int k = 0; k < 3; k++) {
        if (c[k] < 0.0) scale = min(scale, y / max(y - c[k], 1e-9));
        else if (c[k] > 1.0) scale = min(scale, (1.0 - y) / max(c[k] - y, 1e-9));
    }
    return scale < 1.0 ? y + (c - y) * scale : c;
}

// MARK: Grain

static float summed(device const float *table, int edge, float2 at) {
    int2 i = clamp(int2(at), 0, edge - 1);
    float2 f = at - float2(i);
    device const float *row = table + i.y * (edge + 1) + i.x;
    return mix(mix(row[0], row[1], f.x), mix(row[edge + 1], row[edge + 2], f.x), f.y);
}
// The tile repeats without a seam.
static float summedAround(device const float *table, int edge, float2 at) {
    float e = float(edge);
    bool2 over = at >= e;
    float2 rest = select(at, at - e, over);
    float v = summed(table, edge, rest);
    if (over.x) v += summed(table, edge, float2(e, rest.y));
    if (over.y) v += summed(table, edge, float2(rest.x, e));
    if (over.x && over.y) v += summed(table, edge, float2(e));
    return v;
}
static float grainIn(device const float *table, int edge, float2 first, float size) {
    float2 a = first - floor(first / float(edge)) * float(edge), b = a + size;
    return summedAround(table, edge, b) - summedAround(table, edge, float2(a.x, b.y))
         - summedAround(table, edge, float2(b.x, a.y)) + summedAround(table, edge, a);
}

// MARK: Noise and sharpness

static float3 denoised(texture2d<float, access::read> tile, uint2 at, constant Params &p) {
    float3 centre = tile.read(at).rgb;
    if (p.noiseReduction <= 0.0) return centre;
    float3 root = sqrt(centre);
    float y = luminance(root);
    // Square roots make noise about equal in dark and bright parts.
    float range = 0.01 + 0.07 * p.noiseReduction;
    float lumaSum = 0, lumaWeight = 0, colorWeight = 0;
    float3 colorSum = 0;
    for (int j = -MARGIN; j <= MARGIN; j++)
        for (int i = -MARGIN; i <= MARGIN; i++) {
            float3 n = sqrt(tile.read(uint2(int2(at) + int2(i, j))).rgb);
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
    return clean * clean;
}

static float blurredStops(texture2d<float, access::read> tile, uint2 at, constant Params &p) {
    float sum = 0;
    for (int j = -MARGIN; j <= MARGIN; j++)
        for (int i = -MARGIN; i <= MARGIN; i++) {
            float w = p.sharpenWeights[(i + 3) / 4][(i + 3) % 4] * p.sharpenWeights[(j + 3) / 4][(j + 3) % 4];
            if (w > 0.0) sum += w * stops(tile.read(uint2(int2(at) + int2(i, j))).rgb);
        }
    return sum;
}

// MARK: The edit

// An ordered pattern that hides the steps between 256 levels.
static float pattern(uint2 at) {
    uint v = 0, x = at.x ^ at.y, y = at.y;
    for (uint k = 0; k < 3; k++) v |= ((x >> k & 1) << (5 - 2 * k)) | ((y >> k & 1) << (4 - 2 * k));
    return (float(v) + 0.5) / 64.0;
}

kernel void develop(texture2d<float, access::read> tile [[texture(0)]],
                    texture2d<float, access::write> output [[texture(1)]],
                    texture2d<float, access::sample> toneMap [[texture(2)]],
                    texture2d<float, access::sample> detailMap [[texture(3)]],
                    texture2d_array<float, access::sample> masks [[texture(4)]],
                    constant Params &p [[buffer(0)]],
                    constant float *global [[buffer(1)]],
                    constant float *local [[buffer(2)]],
                    constant float *t [[buffer(3)]],
                    device const float *grainA [[buffer(4)]],
                    device const float *grainB [[buffer(5)]],
                    uint2 id [[thread_position_in_grid]]) {
    if (id.x >= output.get_width() || id.y >= output.get_height()) return;
    uint2 at = id + uint(MARGIN);
    float2 pixel = p.offset + float2(id) + 0.5;
    if (tile.read(at).a < 0.5) {
        bool onPaper = all(pixel > p.paper.xy) && all(pixel < p.paper.zw);
        output.write(float4(float3(onPaper ? 1.0 : 0.0), 1), id);
        return;
    }
    float2 uv = pixel / p.frame;
    float2 position = p.origin + uv.x * p.axisX + uv.y * p.axisY;
    float3 color = denoised(tile, at, p);
    float sourceLight = stops(color);

    // What the masks add here. Contrast, whites, blacks and white balance act in another way in a mask.
    float v[LOCAL_COUNT];
    for (int k = 0; k < LOCAL_COUNT; k++) v[k] = 0;
    float shown = 0;
    for (uint m = 0; m < p.maskCount; m++) {
        constant float *row = local + m * uint(MASK_STRIDE);
        float amount = masks.sample(smooth, position, m).r;
        if (row[LOCAL_COUNT + 1] > 0.5) amount = 1.0 - amount;
        if (int(m) == p.overlay) shown = amount;
        amount *= row[LOCAL_COUNT];
        for (int k = 0; k < LOCAL_COUNT; k++) v[k] += amount * row[k];
    }
    const float localExposure = v[0], contrast = v[1], whites = v[4], blacks = v[5], warmth = v[6], tint = v[7];
    const float highlights = global[2] + v[2], shadows = global[3] + v[3];
    const float saturation = global[8] + v[8], vibrance = global[9] + v[9];
    const float clarity = global[10] + v[10], dehaze = global[11] + v[11];

    float gain = exp2(global[0]);
    color *= gain;
    float4 details = detailMap.sample(smooth, position);
    if (dehaze != 0.0) {
        float air = p.airlight * gain;
        float haze = clamp(min(details.w / p.airlight, lowest(color) / air), 0.0, 1.0);
        if (dehaze > 0.0) {
            float through = max(1.0 - 0.95 * min(dehaze, 1.0) * haze, 0.12);
            color = max((color - air * (1.0 - through)) / through, 0.0);
        } else {
            color = mix(color, float3(air * 0.9), min(-dehaze, 1.0) * 0.7 * (0.35 + 0.65 * haze));
        }
    }
    color *= exp2(localExposure);
    if (warmth != 0.0 || tint != 0.0) {
        float before = luminance(color);
        color *= float3(1.0 + 0.3 * warmth, 1.0 - 0.22 * tint, max(1.0 - 0.3 * warmth, 0.0));
        color *= before / max(luminance(color), 1e-9);
    }

    // Brightness in stops. The map gives the brightness of the area around, and keeps to edges.
    float light = dehaze != 0.0 || localExposure != 0.0 ? stops(color) : sourceLight + global[0];
    float area = light;
    if (highlights != 0.0 || shadows != 0.0) {
        float4 m = toneMap.sample(smooth, position);
        float calm = clamp(sourceLight, min(m.z, m.w), max(m.z, m.w));
        area = m.x * calm + m.y + light - sourceLight;
    }
    float change = 0;
    float dark = 1.0 - smoothstep(-4.8, 0.3, area);
    change += shadows * 1.7 * dark * sqrt(dark);
    float span = clamp(p.range.y - p.range.x, 0.1, 8.0);
    change += highlights * max(0.7 * pow(span / 5.0, 2.4), 0.2) * smoothstep(-1.0 - 0.8 * max(span - 5.0, 0.0), 2.8, area);
    change += whites * 0.8 * smoothstep(0.5, 3.0, light);
    change += blacks * 0.8 * (1.0 - smoothstep(-6.0, -1.5, light));
    change += contrast * 0.14 * clamp(light, -6.0, 4.0);
    if (clarity != 0.0) {
        float fine = clamp(sourceLight - (details.x * sourceLight + details.y), -2.5, 2.5);
        change += clarity * 0.85 * fine * (0.35 + 0.65 * exp(-(area / 3.2) * (area / 3.2)));
    }
    if (p.texture != 0.0) {
        float fine = sourceLight - details.z;
        change += p.texture * 1.1 * clamp(fine, -1.0, 1.0) * (1.0 - 0.6 * smoothstep(0.4, 1.6, abs(fine)));
    }
    if (p.sharpening > 0.0) {
        float fine = sourceLight - blurredStops(tile, at, p);
        float edge = p.sharpenMasking > 0.0 ? smoothstep(0.1 * p.sharpenMasking, 0.1 * p.sharpenMasking + 0.06, abs(fine)) : 1.0;
        change += p.sharpening * 7.0 * edge * fine / (1.0 + abs(fine) / 0.07977);
    }
    color *= exp2(change);

    if (p.hasCalibration) color = max(p.calibration * color, 0.0);
    if (p.shadowTint != 0.0) {
        float before = luminance(color);
        float w = 1.0 - smoothstep(-5.0, -0.5, stops(color));
        color.y *= max(1.0 - 0.3 * p.shadowTint * w, 0.0);
        color *= before / max(luminance(color), 1e-9);
    }

    if (p.hasCamera) color = cameraPicture(color, t, p);
    if (p.lightWeight.x >= 0.0 || p.lightWeight.y >= 0.0) {
        float3 c = p.toProPhoto * color;
        if (p.lightWeight.x >= 0.0) c = lightStep(c, t + LIGHT, p.lightWeight.x);
        if (p.lightWeight.y >= 0.0) c = lightStep(c, t + LIGHT + LUT_COUNT, p.lightWeight.y);
        color = p.fromProPhoto * c;
    }
    if (p.hasMixer) color = applyMixer(color, t, p);
    if (p.hasCurves) color = applyCurves(color, t, p);
    if (saturation != 0.0 || vibrance != 0.0 || p.wheelCount > 0) {
        float3 lab = toOklab(color, p);
        float chroma = length(lab.yz), scale = 1.0;
        if (vibrance != 0.0) {
            // Acts most on weak colours, and less on skin.
            float weak = 1.0 - clamp(chroma / 0.22, 0.0, 1.0), skin = 1.0;
            if (vibrance > 0.0) {
                float q = turn(hueOf(lab) - p.skinHue) / 0.35;
                skin = 1.0 - 0.6 * exp(-q * q);
            }
            scale = max(1.0 + vibrance * weak * weak * skin * 1.2, 0.0);
        }
        lab.yz *= scale * max(1.0 + saturation, 0.0);
        if (p.wheelCount > 0) lab = applyGrading(lab, t, p);
        color = fromOklab(lab, p);
    }

    if (p.vignette != 0.0) {
        float aspect = p.frame.x / p.frame.y;
        float2 shape = float2(1.0 + (aspect - 1.0) * 0.5, 1.0 + (1.0 / aspect - 1.0) * 0.5);
        float edge = smoothstep(0.625, 1.225, length((uv * 2.0 - 1.0) * max(shape, 1.0) / max(shape.x, shape.y)));
        color = p.vignette < 0.0 ? color * (1.0 + p.vignette * edge) : color + (1.0 - color) * p.vignette * edge * 0.85;
    }

    color = p.toOutput * color;
    if (!p.hasCamera) color = shoulder(color);
    color = encodeSRGB(clamp(intoGamut(color, p.outputLuma.xyz), 0.0, 1.0));

    if (p.grain > 0.0) {
        float2 first = position * p.grainScale - 0.5 * p.grainCell;
        float grain = (grainIn(grainA, 1280, first, p.grainCell) + grainIn(grainB, 1134, first, p.grainCell))
                    / (p.grainCell * p.grainCell);
        float y = clamp(dot(color, float3(0.2126, 0.7152, 0.0722)), 0.0, 1.0);
        float3 lift = select((color + 0.055) / 2.4, color, color <= 0.04045);
        color += p.grain * grain * (1.0 - decodeSRGB(float3(y)).x) * lift;
    }
    if (p.overlay >= 0) color = mix(color, float3(1.0, 0.1, 0.1), 0.55 * shown);
    float3 level = clamp(color, 0.0, 1.0) * 255.0;
    level = select(min(floor(level + pattern(uint2(int2(floor(pixel))))), 255.0), float3(255.0), level >= 254.9);
    output.write(float4(level / 255.0, 1.0), id);
}

// MARK: Brush

struct Brush {
    int2 first;       // top left pixel of the area to work on
    float radius;     // pixels
    float hardness;
    float opacity;
    uint erases;
    uint count;
};

kernel void clearMask(texture2d<float, access::write> texture [[texture(0)]], uint2 id [[thread_position_in_grid]]) {
    if (id.x < texture.get_width() && id.y < texture.get_height()) texture.write(float4(0), id);
}

// Adds dabs to the stroke. Red is the flow, which builds up where dabs overlap. Green is the soft edge, the highest
// of all dabs, because edges that build up too become hard. A dab is x, y and its flow.
kernel void paintDabs(texture2d<float, access::read_write> stroke [[texture(0)]],
                      constant Brush &b [[buffer(0)]],
                      constant float3 *dabs [[buffer(1)]],
                      uint2 id [[thread_position_in_grid]]) {
    int2 at = b.first + int2(id);
    if (any(at < 0) || at.x >= int(stroke.get_width()) || at.y >= int(stroke.get_height())) return;
    float2 value = stroke.read(uint2(at)).rg;
    float core = min(b.hardness, 0.98) * b.radius;
    for (uint i = 0; i < b.count; i++) {
        float edge = 1.0 - smoothstep(core, b.radius, distance(float2(at) + 0.5, dabs[i].xy));
        if (edge > 0.0) value = float2(value.r + (1.0 - value.r) * dabs[i].z, max(value.g, edge));
    }
    stroke.write(float4(value, 0, 0), uint2(at));
}

static float applied(float old, float2 stroke, constant Brush &b) {
    float s = stroke.r * stroke.g * b.opacity;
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
    masks.write(float4(applied(finished.read(uint2(at)).r, stroke.read(uint2(at)).rg, b)), uint2(at), slice);
}

kernel void finishStroke(texture2d<float, access::read_write> finished [[texture(0)]],
                         texture2d<float, access::read_write> stroke [[texture(1)]],
                         constant Brush &b [[buffer(0)]],
                         uint2 id [[thread_position_in_grid]]) {
    if (id.x >= stroke.get_width() || id.y >= stroke.get_height()) return;
    finished.write(float4(applied(finished.read(id).r, stroke.read(id).rg, b)), id);
    stroke.write(float4(0), id);
}
"""
