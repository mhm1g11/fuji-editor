#pragma once
#include <algorithm>
#include <array>
#include <cmath>
#include <limits>
#include <optional>
#include <vector>

namespace look {

using V3 = std::array<double, 3>;
using M3 = std::array<V3, 3>;
constexpr double inf = std::numeric_limits<double>::infinity();
constexpr double pi = 3.14159265358979323846;

inline V3 operator*(const M3 &m, const V3 &v) {
    V3 r;
    for (int i = 0; i < 3; i++) r[i] = m[i][0] * v[0] + m[i][1] * v[1] + m[i][2] * v[2];
    return r;
}
inline M3 operator*(const M3 &a, const M3 &b) {
    M3 r{};
    for (int i = 0; i < 3; i++)
        for (int j = 0; j < 3; j++)
            for (int k = 0; k < 3; k++) r[i][j] += a[i][k] * b[k][j];
    return r;
}
constexpr M3 identity = {{{1, 0, 0}, {0, 1, 0}, {0, 0, 1}}};

inline std::optional<M3> inverse(const M3 &m) {
    auto c = [&](int a, int b, int d, int e) { return m[a][b] * m[d][e]; };
    M3 r = {{{c(1, 1, 2, 2) - c(1, 2, 2, 1), c(0, 2, 2, 1) - c(0, 1, 2, 2), c(0, 1, 1, 2) - c(0, 2, 1, 1)},
             {c(1, 2, 2, 0) - c(1, 0, 2, 2), c(0, 0, 2, 2) - c(0, 2, 2, 0), c(0, 2, 1, 0) - c(0, 0, 1, 2)},
             {c(1, 0, 2, 1) - c(1, 1, 2, 0), c(0, 1, 2, 0) - c(0, 0, 2, 1), c(0, 0, 1, 1) - c(0, 1, 1, 0)}}};
    double det = m[0][0] * r[0][0] + m[0][1] * r[1][0] + m[0][2] * r[2][0];
    if (!std::isfinite(det) || det == 0) return std::nullopt;
    for (auto &row : r)
        for (auto &v : row) v /= det;
    return r;
}

// Colour spaces, given by the chromaticities of red, green, blue and white.
struct XY { double x, y; };
inline V3 xyz(XY p) { return {p.x / p.y, 1, (1 - p.x - p.y) / p.y}; }
struct Space { XY r, g, b, w; };
constexpr XY D65 = {0.3127, 0.3290}, D50 = {0.3457, 0.3585};
constexpr Space rec2020 = {{0.708, 0.292}, {0.170, 0.797}, {0.131, 0.046}, D65};
constexpr Space prophoto = {{0.734699, 0.265301}, {0.159597, 0.840403}, {0.036598, 0.000105}, D50};
constexpr Space srgb = {{0.64, 0.33}, {0.30, 0.60}, {0.15, 0.06}, D65};

inline M3 toXYZ(const Space &s) {
    V3 r = xyz(s.r), g = xyz(s.g), b = xyz(s.b);
    M3 p = {{{r[0], g[0], b[0]}, {r[1], g[1], b[1]}, {r[2], g[2], b[2]}}};
    V3 k = *inverse(p) * xyz(s.w);
    for (auto &row : p)
        for (int i = 0; i < 3; i++) row[i] *= k[i];
    return p;
}
constexpr M3 coneResponse = {{{0.8951, 0.2664, -0.1614}, {-0.7502, 1.7135, 0.0367}, {0.0389, -0.0685, 1.0296}}};
inline M3 adapt(XY from, XY to) {
    V3 a = coneResponse * xyz(from), b = coneResponse * xyz(to);
    M3 scale = {{{b[0] / a[0], 0, 0}, {0, b[1] / a[1], 0}, {0, 0, b[2] / a[2]}}};
    return *inverse(coneResponse) * scale * coneResponse;
}
inline M3 convert(const Space &a, const Space &b) { return *inverse(toXYZ(b)) * adapt(a.w, b.w) * toXYZ(a); }

// Oklab.
constexpr M3 xyzToLMS = {{{0.8189330101, 0.3618667424, -0.1288597137},
                          {0.0329845436, 0.9293118715, 0.0361456387},
                          {0.0482003018, 0.2643662691, 0.6338517070}}};
constexpr M3 lmsToLab = {{{0.2104542553, 0.7936177850, -0.0040720468},
                          {1.9779984951, -2.4285922050, 0.4505937099},
                          {0.0259040371, 0.7827717662, -0.8086757660}}};
constexpr M3 labToLMS = {{{1, 0.3963377774, 0.2158037573}, {1, -0.1055613458, -0.0638541728}, {1, -0.0894841775, -1.2914855480}}};
inline const M3 &toLMS() {
    static const M3 m = xyzToLMS * toXYZ(rec2020);
    return m;
}
inline const M3 &fromLMS() {
    static const M3 m = *inverse(toLMS());
    return m;
}
inline V3 oklab(const V3 &c) {
    V3 v = toLMS() * c;
    for (auto &x : v) x = std::cbrt(x);
    return lmsToLab * v;
}
inline V3 fromOklab(const V3 &lab) {
    V3 v = labToLMS * lab;
    for (auto &x : v) x = x * x * x;
    return fromLMS() * v;
}

inline double luma(const V3 &c) { return c[0] * 0.2627 + c[1] * 0.6780 + c[2] * 0.0593; }
inline double encode(double v) { return v <= 0.0031308 ? v * 12.92 : 1.055 * std::pow(v, 1 / 2.4) - 0.055; }
inline double decode(double v) { return v <= 0.04045 ? v / 12.92 : std::pow((v + 0.055) / 1.055, 2.4); }
inline double clamp(double v, double a, double b) { return std::min(std::max(v, a), b); }
inline double smooth(double a, double b, double x) {
    double t = clamp((x - a) / (b - a), 0, 1);
    return t * t * (3 - 2 * t);
}
inline double wrap(double a, double n) {
    double r = std::fmod(a, n);
    return r < 0 ? r + n : r;
}

// The tone curve of a camera.
constexpr double grey = 0.18, minEV = -14, maxEV = 10;
constexpr int toneCount = 4096, chromaCount = 8;
using Knots = std::array<std::array<double, 2>, 32>;
struct Tone {
    Knots knots{};
    std::array<double, chromaCount> chroma;
    Tone() { chroma.fill(1); }
    static std::optional<Tone> make(const Knots &k);
    double apply(double y) const;
    /// Like `apply`, but rolls off towards white in stops.
    double rolloff(double y) const;
};
struct ToneMap {
    std::vector<double> lut;
    std::array<double, chromaCount> chroma;
    static ToneMap camera(const Tone &t, bool rolloff = false);
    /// The curve for a photo without a camera look.
    static ToneMap generic();
    double apply(double y) const;
    double chromaScale(double o) const;
};

struct HueSat {
    std::vector<std::array<double, 2>> data;  // 5 values, 72 hues, 5 saturations
    V3 apply(const V3 &rgb) const;
};

struct Look {
    M3 matrix = identity;
    Tone tone;
    std::optional<HueSat> table;
    V3 color(const V3 &x) const {
        V3 p = matrix * x;
        return table ? table->apply(p) : p;
    }
};
Tone defaultTone();

}  // namespace look
