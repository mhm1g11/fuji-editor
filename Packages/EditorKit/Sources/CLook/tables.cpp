// Tables for the sliders. Ported from LightCraft (curve, mixer, grading and light stages) and modified.
#include "include/look.h"
#include "models.h"
#include "support.h"

namespace look {

// MARK: White balance

/// Chromaticity of light with a colour temperature in mired, after Kim et al., in CIE 1960 coordinates.
static std::array<double, 2> locus(double mired) {
    auto kim = [](double t) {
        double x = t <= 4000 ? -0.2661239e9 / (t * t * t) - 0.2343589e6 / (t * t) + 0.8776956e3 / t + 0.179910
                             : -3.0258469e9 / (t * t * t) + 2.1070379e6 / (t * t) + 0.2226347e3 / t + 0.240390;
        double y = t <= 2222 ? ((-1.1063814 * x - 1.34811020) * x + 2.18555832) * x - 0.20219683
                 : t <= 4000 ? ((-0.9549476 * x - 1.37418593) * x + 2.09137015) * x - 0.16748867
                             : ((3.0817580 * x - 5.87338670) * x + 3.75112997) * x - 0.37001483;
        double d = -2 * x + 12 * y + 3;
        return std::array<double, 2>{4 * x / d, 6 * y / d};
    };
    double t = std::max(1e6 / mired, 1000.0);
    if (t >= 1667 && t <= 25000) return kim(t);
    double a = t < 1667 ? 1667 : 24500, b = t < 1667 ? 1717 : 25000;
    auto p = kim(a), q = kim(b);
    double s = (1e6 / t - 1e6 / a) / (1e6 / b - 1e6 / a);
    return {p[0] + (q[0] - p[0]) * s, p[1] + (q[1] - p[1]) * s};
}

/// Adapts from light of this temperature and tint to the white of the working space.
static M3 adaptation(double mired, double tint) {
    auto base = locus(mired), a = locus(mired + 1), b = locus(std::max(mired - 1, 1.0));
    double du = b[0] - a[0], dv = b[1] - a[1], length = std::max(std::hypot(du, dv), 1e-12);
    double nu = -dv / length, nv = du / length;
    if (nv < 0) {
        nu = -nu;
        nv = -nv;
    }
    auto white = [&](double offset) {
        double u = base[0] + nu * offset, v = base[1] + nv * offset, d = 2 * u - 8 * v + 4;
        return xyz({3 * u / d, 2 * v / d});
    };
    // Strong tints stop before a cone response reaches zero.
    V3 plain = white(0), wanted = white(tint / 3000);
    V3 from = coneResponse * plain, to = coneResponse * wanted, reference = coneResponse * xyz(D65);
    double share = 1;
    for (int i = 0; i < 3; i++) {
        double floor = std::min(reference[i] * 0.05, from[i]);
        if (to[i] < floor) share = std::min(share, (from[i] - floor) / (from[i] - to[i]));
    }
    for (int i = 0; i < 3; i++) wanted[i] = plain[i] + share * (wanted[i] - plain[i]);
    double sum = wanted[0] + wanted[1] + wanted[2];
    static const M3 to2020 = *inverse(toXYZ(rec2020)), from2020 = toXYZ(rec2020);
    return to2020 * adapt({wanted[0] / sum, wanted[1] / sum}, D65) * from2020;
}

/// `warmer` in mired. As shot counts as 6500 K.
static M3 whiteBalance(double warmer, double tint) {
    const double shot = 1e6 / 6500;
    M3 m = adaptation(clamp(shot - warmer, 20, 500), tint) * *inverse(adaptation(shot, 0));
    double y = luma(m * V3{1, 1, 1});
    for (auto &row : m)
        for (double &v : row) v /= y;
    return m;
}

// MARK: Calibration

static M3 calibration(const float *v) {
    M3 p{};
    for (int i = 0; i < 3; i++) {
        V3 e{};
        e[i] = 1;
        V3 lab = oklab(e);
        double hue = std::atan2(lab[2], lab[1]) + clamp(v[i * 2], -100, 100) / 100 * 0.5;
        double chroma = std::hypot(lab[1], lab[2]) * (1 + clamp(v[i * 2 + 1], -100, 100) / 100 * 0.6);
        V3 q = fromOklab({lab[0], chroma * std::cos(hue), chroma * std::sin(hue)});
        for (int r = 0; r < 3; r++) p[r][i] = q[r];
    }
    auto inv = inverse(p);
    if (!inv) return identity;
    V3 k = *inv * V3{1, 1, 1};
    for (auto &row : p)
        for (int i = 0; i < 3; i++) row[i] *= k[i];
    return p;
}

// MARK: Contrast and blacks

/// Fills one table and returns the share of the per-channel form, or -1 at neutral.
static float light(const double *fit, bool isSigned, bool mixes, double amount, float *lut) {
    amount = clamp(amount, -100, 100);
    if (amount == 0) return -1;
    const double *shape = fit + (amount > 0 ? 0 : 11), *law = fit + (amount > 0 ? 22 : 24);
    double d[12] = {};
    std::copy(shape, shape + 11, d);
    if (isSigned) d[0] = 0;
    double tau = clamp(std::exp(law[0]), 1e-3, 1e3);
    double strength = std::pow((1 - std::exp(-std::abs(amount) / 100 / tau)) / (1 - std::exp(-1 / tau)), std::exp(law[1]));
    double top = 0;
    for (int i = 0, k = 1; i < LOOK_LUT_COUNT; i++) {
        double v = double(i) / (LOOK_LUT_COUNT - 1);
        while (k < 11 && v > model::knots[k]) k++;
        double shift = d[k - 1] + (v - model::knots[k - 1]) / (model::knots[k] - model::knots[k - 1]) * (d[k] - d[k - 1]);
        top = std::max(top, amount > 0 ? v + strength * shift : std::max(v - strength * shift, 0.0));
        lut[i] = float(decode(top));
    }
    return mixes ? float(1 / (1 + std::exp(-fit[amount > 0 ? 26 : 27]))) : 1;
}

// MARK: Curves

static double bump(double x, double p, double q) {
    double peak = p / (p + q);
    return std::exp(p * std::log(clamp(x, 1e-12, 1) / peak) + q * std::log(clamp(1 - x, 1e-12, 1) / (1 - peak)));
}

static double response(const double fit[2][2][7], double amount, double x) {
    if (amount == 0) return 0;
    double t = std::min(std::abs(amount) / 100, 1.0), sum = 0;
    for (auto &b : fit[amount < 0 ? 0 : 1])
        sum += (b[0] * t + b[1] * t * t + b[2] * t * t * t) * bump(x, std::exp(b[3] + b[4] * t), std::exp(b[5] + b[6] * t));
    return sum;
}

using Lut = std::vector<double>;
static Lut line() {
    Lut l(LOOK_LUT_COUNT);
    for (int i = 0; i < LOOK_LUT_COUNT; i++) l[i] = double(i) / (LOOK_LUT_COUNT - 1);
    return l;
}
static void rise(Lut &l) {
    for (size_t i = 1; i < l.size(); i++) l[i] = std::max(l[i], l[i - 1]);
}
static double at(const Lut &l, double x) {
    double f = clamp(x, 0, 1) * double(l.size() - 1);
    size_t i = std::min(size_t(f), l.size() - 2);
    return l[i] + (l[i + 1] - l[i]) * (f - double(i));
}

/// Monotone cubic through the points.
static Lut pointCurve(const double *xy, int count) {
    std::vector<std::array<double, 2>> p;
    for (int i = 0; i < count; i++) p.push_back({xy[i * 2], xy[i * 2 + 1]});
    std::stable_sort(p.begin(), p.end(), [](auto &a, auto &b) { return a[0] < b[0]; });
    p.erase(std::unique(p.begin(), p.end(), [](auto &a, auto &b) { return b[0] - a[0] < 1e-9; }), p.end());
    Lut lut = line();
    size_t n = p.size();
    if (n < 2) return lut;
    std::vector<double> d(n - 1), m(n);
    for (size_t i = 0; i + 1 < n; i++) d[i] = (p[i + 1][1] - p[i][1]) / (p[i + 1][0] - p[i][0]);
    m[0] = d[0];
    m[n - 1] = d[n - 2];
    for (size_t i = 1; i + 1 < n; i++) m[i] = d[i - 1] * d[i] <= 0 ? 0 : (d[i - 1] + d[i]) / 2;
    for (size_t i = 0; i + 1 < n; i++) {
        double r = std::hypot(m[i], m[i + 1]), limit = 3 * std::abs(d[i]);
        if (r > limit) {
            m[i] *= limit / r;
            m[i + 1] *= limit / r;
        }
    }
    for (double &v : lut) {
        double x = v;
        if (x <= p[0][0]) {
            v = p[0][1];
        } else if (x >= p[n - 1][0]) {
            v = p[n - 1][1];
        } else {
            size_t i = 0;
            while (x > p[i + 1][0]) i++;
            double h = p[i + 1][0] - p[i][0], t = (x - p[i][0]) / h, t2 = t * t, t3 = t2 * t;
            v = (2 * t3 - 3 * t2 + 1) * p[i][1] + (t3 - 2 * t2 + t) * h * m[i] + (3 * t2 - 2 * t3) * p[i + 1][1] + (t3 - t2) * h * m[i + 1];
        }
    }
    return lut;
}

static void curves(const look_settings &s, float *tables, look_facts &facts) {
    bool hasRegions = false, hasPoints = false;
    for (float v : s.regions) hasRegions |= v != 0;
    for (int n : s.curve_counts) hasPoints |= n >= 2;
    facts.has_curves = hasRegions || hasPoints || s.whites != 0;
    Lut all = line();
    if (hasRegions)
        for (double &v : all) {
            double x = v;
            for (int r = 0; r < 4; r++) v += response(model::regions[r], s.regions[r], x);
            v = clamp(v, 0, 1);
        }
    rise(all);
    if (s.whites != 0) {
        Lut whites = line();
        for (double &v : whites) v = clamp(v + response(model::whites, s.whites, v), 0, 1);
        rise(whites);
        for (double &v : all) v = at(whites, v);
    }
    if (s.curve_counts[0] >= 2) {
        Lut master = pointCurve(s.curves[0], s.curve_counts[0]);
        for (double &v : all) v = at(master, v);
    }
    float *out = tables + LOOK_CURVES;
    for (int c = 1; c < 4; c++) {
        Lut l = pointCurve(s.curves[c], s.curve_counts[c]);
        out = std::copy(l.begin(), l.end(), out);
    }
    std::copy(all.begin(), all.end(), out);
}

// MARK: Mixer

static void mixer(const look_settings &s, float *out, look_facts &facts) {
    // The same lightness and chroma keys are in the shader.
    const double lights[3] = {0.55, 0.78, 0.92}, chromas[3][3] = {{0.07, 0.13, 0.19}, {0.045, 0.09, 0.14}, {0.025, 0.05, 0.09}};
    for (float v : s.mixer) facts.has_mixer |= v != 0;
    for (int row = 0; row < 9; row++)
        for (int k = 0; k < 3; k++)
            for (int bin = 0; bin < 72; bin++) {
                double l = (lights[row / 3] - 0.75) / 0.15, c = (chromas[row / 3][row % 3] - 0.09) / 0.05, sum = k == 1 ? 1 : 0;
                for (int i = 0; i < 24; i++) {
                    double t = clamp(s.mixer[i] / 100.0, -1, 1), a = std::abs(t);
                    if (t == 0) continue;
                    const double *g = model::kinds[i % 3][k], *band = model::bands[i / 3];
                    double gain = t < 0 ? ((g[2] * a + g[1]) * a + g[0]) * a : ((g[5] * a + g[4]) * a + g[3]) * a;
                    double d = wrap(bin * 5 - band[0] + 180, 360) - 180, z = d / std::exp(d < 0 ? band[1] : band[2]);
                    double r = model::amps[i / 3][i % 3][k] * gain * std::exp(-0.5 * z * z) * std::exp(g[6] * c + g[7] * l);
                    if (k == 0) sum += r * pi / 180;
                    if (k == 1) sum *= std::max(1 + r, 0.0);
                    if (k == 2) sum += r;
                }
                *out++ = float(sum);
            }
}

// MARK: Grading

static void grading(const look_settings &s, float *out, look_facts &facts) {
    auto fourier = [](const double *c, double h) {
        double sum = c[0];
        for (int k = 1; k <= 4; k++) sum += c[k * 2 - 1] * std::cos(k * h) + c[k * 2] * std::sin(k * h);
        return sum;
    };
    for (int w = 0; w < 3; w++) {
        double h = s.grading[w * 2] * pi / 180, a = clamp(s.grading[w * 2 + 1] / 100.0, 0, 1);
        if (a <= 0) continue;
        double angle = h + fourier(model::tintAngle, h);
        double size = std::exp(fourier(model::tintSize, h) + model::wheelSize[w]) * a
                    * (1 + model::wheelSat[w][0] * (a - 1) + model::wheelSat[w][1] * (a - 1) * (a - 1));
        *out++ = float(size * std::cos(angle));
        *out++ = float(size * std::sin(angle));
        for (int i = 0; i < 65; i++) {
            double sum = 0;
            // Blending and balance stay in the middle, so only the first constant of each group counts.
            for (const double *q : {model::share[w], model::share[w] + 15})
                sum += q[0] * bump(i / 64.0, std::exp(q[5]), std::exp(q[10]));
            *out++ = float(std::max(sum, 0.0));
        }
        const double *d = model::damping[w];
        for (double c : {0.04, 0.08, 0.12})
            for (int j = 0; j < 6; j++) {
                double angle = (15 + 30 * j) * pi / 180;
                *out++ = float(1 + std::pow(c / 0.12, std::exp(d[3])) * (d[0] + d[1] * std::cos(angle) + d[2] * std::cos(2 * angle)));
            }
        facts.wheel_count++;
    }
}

}  // namespace look

using namespace look;

static void store(const M3 &m, float *out) {
    for (int i = 0; i < 9; i++) out[i] = float(m[i / 3][i % 3]);
}

void look_tables(const look_camera *camera, const look_settings *settings, float *tables, look_facts *facts) {
    *facts = {};
    Tone tone;
    for (int i = 0; i < 64; i++) tone.knots[i / 2][i % 2] = camera->knots[i];
    for (int i = 0; i < 8; i++) tone.chroma[i] = camera->chroma[i];
    ToneMap map = ToneMap::camera(tone, true);
    std::copy(map.lut.begin(), map.lut.end(), tables + LOOK_TONE);
    std::copy(map.chroma.begin(), map.chroma.end(), tables + LOOK_CHROMA);
    double grows = map.chroma[7], falls = 0;
    for (int i = 0; i < 7; i++) {
        double d = map.chroma[i + 1] - map.chroma[i], left = map.chroma[i] + i * d, right = map.chroma[i + 1] + (i + 1) * d;
        grows = std::max({grows, left, right});
        falls = std::max({falls, -left, -right});
    }
    facts->chroma_need[0] = float(grows);
    facts->chroma_need[1] = float(falls);
    for (double v : map.chroma) facts->has_chroma |= v != 1;
    facts->light_weight[0] = light(model::contrast, true, false, settings->contrast, tables + LOOK_LIGHT);
    facts->light_weight[1] = light(model::blacks, false, true, settings->blacks, tables + LOOK_LIGHT + LOOK_LUT_COUNT);
    curves(*settings, tables, *facts);
    mixer(*settings, tables + LOOK_MIXER, *facts);
    grading(*settings, tables + LOOK_GRADING, *facts);
    for (float v : settings->calibration) facts->has_calibration |= v != 0;
    store(calibration(settings->calibration), facts->calibration);
}

void look_white_balance(float warmer, float tint, float out[9]) { store(whiteBalance(warmer, tint), out); }

void look_matrices(float to_prophoto[9], float from_prophoto[9], float to_lms[9], float from_lms[9]) {
    store(convert(rec2020, prophoto), to_prophoto);
    store(convert(prophoto, rec2020), from_prophoto);
    store(toLMS(), to_lms);
    store(fromLMS(), from_lms);
}

float look_skin_hue(void) {
    // The sRGB colour with a hue of 25 degrees.
    V3 lab = oklab(convert(srgb, rec2020) * V3{1, decode(25.0 / 60), 0});
    return float(std::atan2(lab[2], lab[1]));
}

void look_sharpening(float scale, float weights[7], float *gain) {
    double raw = std::max(scale, 0.0f), sigma = clamp(raw, 0.5, 1), sum = 0, response = 0;
    int reach = int(std::ceil(3 * sigma));
    for (int i = -3; i <= 3; i++) sum += weights[i + 3] = std::abs(i) <= reach ? float(std::exp(-0.5 * i * i / (sigma * sigma))) : 0;
    for (int i = -3; i <= 3; i++) {
        weights[i + 3] /= float(sum);
        response += i % 2 == 0 ? weights[i + 3] : -weights[i + 3];
    }
    *gain = 1;
    if (raw < 1) {
        double ratio = -std::expm1(-0.5 * pi * pi * raw * raw) / std::max(1 - response, 1e-6);
        *gain = float(1 + (ratio - 1) * clamp((1 - raw) / 0.5, 0, 1));
    }
}
