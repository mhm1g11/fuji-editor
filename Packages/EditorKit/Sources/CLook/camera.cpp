// Fits the camera's look from its JPEG. Ported from LightCraft (camera_preview) and modified.
#include "include/look.h"
#include "support.h"
#include <functional>

namespace look {

// MARK: Tone curve

std::optional<Tone> Tone::make(const Knots &k) {
    double px = 0, py = 0;
    for (auto &p : k) {
        if (!std::isfinite(p[0]) || !std::isfinite(p[1]) || p[0] <= px || p[1] < py || p[1] >= 1) return std::nullopt;
        px = p[0];
        py = p[1];
    }
    Tone t;
    t.knots = k;
    return t;
}

double Tone::apply(double y) const {
    if (!std::isfinite(y) || y <= 0) return 0;
    double px = 0, py = 0;
    for (auto &p : knots) {
        if (y <= p[0]) return py + (y - px) / (p[0] - px) * (p[1] - py);
        px = p[0];
        py = p[1];
    }
    auto &a = knots[30], &b = knots[31];
    double slope = clamp((b[1] - a[1]) / (b[0] - a[0]), 0.1, 16);
    return 1 - (1 - b[1]) * std::exp(-(y - b[0]) * slope / std::max(1 - b[1], 0.01));
}

double Tone::rolloff(double y) const {
    auto &a = knots[30], &b = knots[31];
    if (!std::isfinite(y) || y <= b[0]) return apply(y);
    double slope = std::max((b[1] - a[1]) / (b[0] - a[0]), 0.0), gap = 1 - b[1];
    double c = slope * b[0] / gap, d = std::max(0.1 * b[0] / gap - c, 0.0);
    double u = y / b[0] - 1;
    return 1 - gap / (1 + c * u + d * std::max(u - std::log1p(u), 0.0));
}

ToneMap ToneMap::camera(const Tone &t, bool rolloff) {
    ToneMap m;
    m.chroma = t.chroma;
    m.lut.resize(toneCount);
    for (int i = 0; i < toneCount; i++) {
        double y = grey * std::exp2(minEV + (maxEV - minEV) * i / (toneCount - 1));
        m.lut[i] = rolloff ? t.rolloff(y) : t.apply(y);
    }
    return m;
}

ToneMap ToneMap::generic() {
    ToneMap m;
    m.chroma.fill(1);
    m.lut.resize(toneCount);
    double white = grey * std::exp2(2.9), pre = 1 + grey / white;
    for (int i = 0; i < toneCount; i++) {
        double y = grey * std::exp2(minEV + (maxEV - minEV) * i / (toneCount - 1)) * pre;
        m.lut[i] = clamp(y * (1 + y / (white * white)) / (1 + y), 0, 1);
    }
    return m;
}

double ToneMap::apply(double y) const {
    if (!(y > 0)) return 0;
    double ev = std::log2(y / grey);
    double f = clamp((ev - minEV) / (maxEV - minEV), 0, 1) * (toneCount - 1);
    int i = std::min(int(f), toneCount - 2);
    double v = lut[i] + (lut[i + 1] - lut[i]) * (f - i);
    return ev < minEV ? v * (y / (grey * std::exp2(minEV))) : v;
}

double ToneMap::chromaScale(double o) const {
    if (!std::isfinite(o)) return 1;
    double f = clamp(o, 0, 1) * (chromaCount - 1);
    int i = std::min(int(f), chromaCount - 2);
    return chroma[i] + (chroma[i + 1] - chroma[i]) * (f - i);
}

Tone defaultTone() {
    ToneMap map = ToneMap::generic();
    Knots k;
    for (int i = 0; i < 32; i++) {
        double x = grey * std::exp2(-8 + 10.6 * i / 31);
        k[i] = {x, map.apply(x)};
    }
    return *Tone::make(k);
}

// MARK: Hue and saturation table

static const M3 &toPro() {
    static const M3 m = convert(rec2020, prophoto);
    return m;
}
static const M3 &fromPro() {
    static const M3 m = *inverse(toPro());
    return m;
}

constexpr int hues = 72, sats = 5, vals = 5;

/// Hue in degrees and saturation.
static std::optional<std::array<double, 2>> hueSaturation(const V3 &p) {
    double high = std::max({p[0], p[1], p[2]}), low = std::min({p[0], p[1], p[2]}), d = high - low;
    if (!std::isfinite(high) || !std::isfinite(low) || high <= 0) return std::nullopt;
    if (d <= 0) return std::array<double, 2>{0, 0};
    double h = high == p[0] ? wrap((p[1] - p[2]) / d, 6) : high == p[1] ? (p[2] - p[0]) / d + 2 : (p[0] - p[1]) / d + 4;
    return std::array<double, 2>{h * 60, d / high};
}

V3 HueSat::apply(const V3 &rgb) const {
    V3 p = toPro() * rgb;
    auto hs = hueSaturation(p);
    if (!hs) return rgb;
    double high = std::max({p[0], p[1], p[2]});
    double hf = wrap((*hs)[0], 360) / 360 * hues;
    int h0 = std::min(int(hf), hues - 1), h1 = (h0 + 1) % hues;
    double th = clamp(hf - h0, 0, 1);
    auto axis = [](double x, int n) {
        double f = clamp(x, 0, 1) * (n - 1);
        int i = std::min(int(f), n - 2);
        return std::pair<int, double>(i, f - i);
    };
    auto [s0, ts] = axis((*hs)[1], sats);
    auto [v0, tv] = axis(encode(std::min(high, 1.0)), vals);
    double shift = 0, scale = 0;
    for (int k = 0; k < 8; k++) {
        double w = (k & 1 ? ts : 1 - ts) * (k & 2 ? th : 1 - th) * (k & 4 ? tv : 1 - tv);
        auto &e = data[((v0 + (k >> 2)) * hues + (k & 2 ? h1 : h0)) * sats + s0 + (k & 1)];
        shift += w * e[0];
        scale += w * e[1];
    }
    double s = (*hs)[1], s2 = std::min(s * scale, std::max(s, 1.0));
    double h = wrap((*hs)[0] + shift, 360) / 60;
    int sector = std::min(int(h), 5);
    double f = h - sector, a = high * (1 - s2), b = high * (1 - s2 * f), c = high * (1 - s2 * (1 - f));
    V3 q = sector == 0 ? V3{high, c, a} : sector == 1 ? V3{b, high, a} : sector == 2 ? V3{a, high, c}
         : sector == 3 ? V3{a, b, high} : sector == 4 ? V3{c, a, high} : V3{high, a, b};
    V3 out = fromPro() * q;
    // The table sets colour only, so the luminance stays.
    double before = luma(rgb), after = luma(out);
    if (!(before > 0) || !(after > 0) || !std::isfinite(after)) return rgb;
    double w = smooth(0.15, 0.25, after / before);
    for (int i = 0; i < 3; i++) out[i] = rgb[i] + (out[i] * before / after - rgb[i]) * w;
    return out;
}

// MARK: Pairs of decode and JPEG

using Pair = std::pair<V3, V3>;
using Pairs = std::vector<Pair>;
struct Picture {
    int w = 0, h = 0;
    std::vector<V3> data;
};

static bool inside(const V3 &v, double low, double high) {
    return std::all_of(v.begin(), v.end(), [&](double x) { return x > low && x < high; });
}
static bool positive(const V3 &v) {
    return std::all_of(v.begin(), v.end(), [](double x) { return std::isfinite(x) && x >= 0; });
}

/// What the screen shows for scene light.
static V3 displayed(V3 scene, const ToneMap &tone) {
    for (auto &v : scene) v = std::max(v, 0.0);
    double y = luma(scene);
    if (y <= 0) return {0, 0, 0};
    double o = tone.apply(y), k = tone.chromaScale(o);
    for (auto &v : scene) v = o + (v * o / y - o) * k;
    return scene;
}

static double contrast(const Picture &p, int i) {
    int x = i % p.w, y = i / p.w;
    double low = inf, high = 0;
    for (int b = std::max(0, y - 1); b < std::min(p.h, y + 2); b++)
        for (int a = std::max(0, x - 1); a < std::min(p.w, x + 2); a++) {
            double l = luma(p.data[b * p.w + a]);
            if (std::isnan(l)) continue;
            low = std::min(low, l);
            high = std::max(high, l);
        }
    return high / std::max(low, 1e-4);
}
constexpr double edgeContrast = 3;
static bool isEdge(const Picture &a, const Picture &b, int i, bool avoid) {
    return avoid && (contrast(a, i) > edgeContrast || contrast(b, i) > edgeContrast);
}

static bool isColorPair(const V3 &x, const V3 &y) {
    double l = luma(y);
    return inside(x, 0.001, 1.5) && inside(y, 0.004, 0.98) && l >= 0.015 && l < 0.85;
}

static bool collect(const Picture &sensor, const Picture &jpeg, double minChroma, bool avoidEdges, Pairs &pairs, Pairs &bright) {
    size_t colored = 0;
    for (size_t i = 0; i < sensor.data.size(); i++) {
        auto &x = sensor.data[i], &y = jpeg.data[i];
        if (isEdge(sensor, jpeg, int(i), avoidEdges) || !inside(x, 0.001, 1.5) || !positive(y)) continue;
        double l = luma(y);
        if (l >= 0.015 && l <= 1) bright.push_back({x, y});
        if (!isColorPair(x, y)) continue;
        colored += *std::max_element(y.begin(), y.end()) - *std::min_element(y.begin(), y.end()) > minChroma;
        pairs.push_back({x, y});
    }
    return pairs.size() >= 256 && colored >= pairs.size() / 20;
}

// MARK: Tone fit

constexpr double maxElasticity = 4, repairElasticity = 2, black = 0.002;
using Samples = std::vector<std::array<double, 2>>;

static double logLevel(const Knots &k, int i) { return std::log(k[i][1] + black); }
static double level(double v) { return std::max(std::exp(v) - black, 0.0); }

/// Takes out steps that are steeper than any real camera curve.
static std::optional<Knots> limitElasticity(Knots k, const Samples &pairs) {
    auto u = [&](int i) { return std::log(k[i][0]); };
    auto slope = [&](const Knots &q, int a, int b) { return (logLevel(q, b) - logLevel(q, a)) / (u(b) - u(a)); };
    auto error = [&](const Knots &q) {
        auto tone = Tone::make(q);
        if (!tone) return inf;
        double sum = 0;
        for (auto &p : pairs) sum += std::abs(tone->apply(p[0]) - p[1]);
        return sum;
    };
    for (int round = 0; round < 64; round++) {
        int i = 0;
        while (i < 31 && !(slope(k, i, i + 1) > maxElasticity)) i++;
        if (i == 31) return k;
        int lo = i, hi = i + 1;
        while (slope(k, lo, hi) > maxElasticity && !(lo == 0 && hi == 31)) {
            lo = std::max(lo - 1, 0);
            hi = std::min(hi + 1, 31);
        }
        Knots pinned = k, free = k;
        bool pinnedOK = slope(k, lo, hi) <= maxElasticity, hasFree = lo == 0 || hi == 31;
        if (pinnedOK)
            for (int j = lo + 1; j < hi; j++)
                pinned[j][1] = level(logLevel(k, lo) + (logLevel(k, hi) - logLevel(k, lo)) * (u(j) - u(lo)) / (u(hi) - u(lo)));
        if (lo == 0) {
            for (int j = 0; j <= i; j++)
                free[j][1] = level(std::max(logLevel(k, j), logLevel(k, i + 1) - repairElasticity * (u(i + 1) - u(j))));
        } else if (hi == 31) {
            for (int j = i + 1; j < 32; j++)
                free[j][1] = level(std::min(logLevel(k, j), logLevel(k, i) + repairElasticity * (u(j) - u(i))));
        }
        if (!pinnedOK && !hasFree) return std::nullopt;
        Knots next = !hasFree ? pinned : !pinnedOK ? free : error(free) < error(pinned) ? free : pinned;
        if (next == k) return std::nullopt;
        k = next;
    }
    return std::nullopt;
}

enum class ToneFit { quantile, conditionalMedian };

static std::optional<Tone> fitTone(ToneFit fit, Samples pairs) {
    if (pairs.size() < 128) return std::nullopt;
    for (auto &p : pairs)
        if (!std::isfinite(p[0]) || p[0] <= 0 || !std::isfinite(p[1])) return std::nullopt;
    size_t n = pairs.size();
    std::vector<double> ys(n);
    std::stable_sort(pairs.begin(), pairs.end(), [](auto &a, auto &b) { return a[0] < b[0]; });
    for (size_t i = 0; i < n; i++) ys[i] = pairs[i][1];
    if (fit == ToneFit::quantile) std::sort(ys.begin(), ys.end());
    Knots k;
    for (size_t i = 0; i < 32; i++) {
        size_t a = i * n / 32, b = (i + 1) * n / 32, mid = a + (b - a) / 2;
        if (fit == ToneFit::conditionalMedian) std::sort(ys.begin() + a, ys.begin() + b);
        k[i] = {pairs[mid][0], ys[mid]};
    }
    if (k[31][0] < k[0][0] * 1.2) return std::nullopt;
    if (fit == ToneFit::conditionalMedian) {
        // Medians of neighbours can fall. Pool them until they rise.
        std::vector<std::pair<double, int>> blocks;
        for (auto &p : k) {
            blocks.push_back({p[1], 1});
            while (blocks.size() >= 2) {
                auto a = blocks[blocks.size() - 2], b = blocks.back();
                if (a.first <= b.first) break;
                blocks.resize(blocks.size() - 2);
                blocks.push_back({(a.first * a.second + b.first * b.second) / (a.second + b.second), a.second + b.second});
            }
        }
        int first = 0;
        for (auto &b : blocks) {
            if (std::log2(k[first + b.second - 1][0] / k[first][0]) > 0.5) return std::nullopt;
            for (int j = 0; j < b.second; j++) k[first + j][1] = b.first;
            first += b.second;
        }
    }
    auto limited = limitElasticity(k, pairs);
    return limited ? Tone::make(*limited) : std::nullopt;
}

static double rankCorrelation(const Samples &pairs) {
    size_t n = pairs.size();
    auto ranks = [&](int c) {
        std::vector<size_t> order(n);
        for (size_t i = 0; i < n; i++) order[i] = i;
        std::stable_sort(order.begin(), order.end(), [&](size_t a, size_t b) { return pairs[a][c] < pairs[b][c]; });
        std::vector<double> r(n);
        for (size_t start = 0, end; start < n; start = end) {
            end = start + 1;
            while (end < n && pairs[order[end]][c] == pairs[order[start]][c]) end++;
            for (size_t i = start; i < end; i++) r[order[i]] = (start + end - 1) / 2.0;
        }
        return r;
    };
    auto a = ranks(0), b = ranks(1);
    double mean = (n - 1.0) / 2, ab = 0, aa = 0, bb = 0;
    for (size_t i = 0; i < n; i++) {
        ab += (a[i] - mean) * (b[i] - mean);
        aa += (a[i] - mean) * (a[i] - mean);
        bb += (b[i] - mean) * (b[i] - mean);
    }
    return aa > 0 && bb > 0 ? ab / std::sqrt(aa * bb) : 0;
}

struct Sample {
    double scene, jpeg;
    bool held, saturated;
};
using Color = std::function<V3(const V3 &)>;
static double gamma(double v) { return std::pow(std::max(v, 0.0), 1 / 2.2); }

/// A curve from the mid-tones, continued with dark pairs when they improve it.
static std::optional<std::pair<Tone, bool>> fitSampled(ToneFit fit, const std::vector<Sample> &midtones,
                                                       const std::vector<Sample> &eligible, bool skipSaturated) {
    auto training = [&](const std::vector<Sample> &samples) {
        Samples r;
        for (auto &p : samples)
            if (!p.held && !(skipSaturated && p.saturated)) r.push_back({p.scene, p.jpeg});
        return r;
    };
    auto original = fitTone(fit, training(midtones));
    if (skipSaturated && !original) return std::nullopt;
    auto plain = [&]() -> std::optional<std::pair<Tone, bool>> {
        if (!original) return std::nullopt;
        return std::make_pair(*original, false);
    };
    size_t dark = 0;
    Samples held;
    for (auto &p : eligible) {
        if ((skipSaturated && p.saturated) || p.jpeg >= 0.015) continue;
        dark++;
        if (p.held) held.push_back({p.scene, p.jpeg});
    }
    if (dark < 96 || held.size() < 32 || rankCorrelation(held) < 0.5) return plain();
    auto candidate = fitTone(fit, training(eligible));
    if (!candidate) return plain();
    if (original) {
        auto error = [&](const Tone &t) {
            double sum = 0;
            for (auto &p : held) sum += std::pow(gamma(t.apply(p[0])) - gamma(p[1]), 2);
            return sum;
        };
        if (!(error(*candidate) < error(*original) * 0.99)) return plain();
    }
    return std::make_pair(*candidate, true);
}

/// The best curve, and a second choice.
static std::optional<std::pair<Tone, std::optional<Tone>>> chooseTone(ToneFit fit, const Pairs &pairs, const Picture &sensor,
                                                                     const Picture &jpeg, bool avoidEdges, const Color &color) {
    auto sample = [&](const V3 &x, const V3 &y, bool held) {
        V3 c = color(x);
        for (auto &v : c) v = std::max(v, 0.0);
        auto hs = hueSaturation(y);
        return Sample{luma(c), luma(y), held, hs && (*hs)[1] > 0.9};
    };
    std::vector<Sample> midtones, eligible, shadows;
    for (size_t i = 0; i < pairs.size(); i++) midtones.push_back(sample(pairs[i].first, pairs[i].second, i % 3 == 0));
    size_t colors = 0, extra = 0;
    for (size_t i = 0; i < sensor.data.size(); i++) {
        auto &x = sensor.data[i], &y = jpeg.data[i];
        if (isEdge(sensor, jpeg, int(i), avoidEdges) || !inside(x, 0.0001, 1.5) || !positive(y)) continue;
        double l = luma(y);
        if (!(l >= 0.0003 && l < 0.85)) continue;
        bool held = (isColorPair(x, y) ? colors : extra)++ % 3 == 0;
        Sample p = sample(x, y, held);
        if (!std::isfinite(p.scene) || p.scene <= 0) continue;
        if (held && !p.saturated && p.jpeg < 0.015) shadows.push_back(p);
        eligible.push_back(p);
    }
    auto original = fitSampled(fit, midtones, eligible, false);
    if (!original) return std::nullopt;
    using Choice = std::pair<Tone, std::optional<Tone>>;
    Choice keep{original->first, std::nullopt};
    auto isSaturated = [](const Sample &p) { return p.saturated; };
    if (std::none_of(midtones.begin(), midtones.end(), isSaturated) && std::none_of(eligible.begin(), eligible.end(), isSaturated))
        return keep;
    auto filtered = fitSampled(fit, midtones, eligible, true);
    if (!filtered || filtered->first.knots == original->first.knots) return keep;
    auto gainOf = [&](const Sample &p) {
        double target = gamma(p.jpeg);
        return std::abs(gamma(original->first.apply(p.scene)) - target) - std::abs(gamma(filtered->first.apply(p.scene)) - target);
    };
    double gain = 0;
    size_t held = 0;
    for (auto &p : midtones)
        if (p.held && !p.saturated) {
            gain += gainOf(p);
            held++;
        }
    bool use = held >= 32 && gain * 255 / held >= 0.5;
    if (use && original->second && !filtered->second) {
        double dark = 0;
        for (auto &p : shadows) dark += gainOf(p);
        use = !shadows.empty() && dark >= 0;
    }
    return use ? Choice{filtered->first, original->first} : keep;
}

// MARK: Colour fit

static bool isPlausible(const M3 &m) {
    for (int r = 0; r < 3; r++)
        for (int c = 0; c < 3; c++) {
            if (!std::isfinite(m[r][c]) || std::abs(m[r][c]) >= 8) return false;
            if (c != r && m[r][c] > 0 && m[r][r] < 1.5 * m[r][c]) return false;
        }
    return true;
}
/// How far the matrix tints grey.
static double neutralTint(const M3 &m) {
    double low = inf, high = -inf;
    for (auto &r : m) {
        low = std::min(low, r[0] + r[1] + r[2]);
        high = std::max(high, r[0] + r[1] + r[2]);
    }
    return low > 0 ? high / low : inf;
}
constexpr double maxTint = 1.10;

/// A regularised matrix, and the plain least-squares one.
static std::optional<std::pair<M3, M3>> fitMatrix(const Pairs &pairs) {
    M3 gram{}, cross{};
    for (size_t i = 0; i < pairs.size(); i++) {
        auto &[x, y] = pairs[i];
        double lx = luma(x), ly = luma(y);
        if (i % 3 == 0 || lx <= 0 || ly <= 0) continue;
        for (int r = 0; r < 3; r++)
            for (int c = 0; c < 3; c++) {
                gram[r][c] += x[r] * x[c] / (lx * lx);
                cross[r][c] += y[r] * x[c] / (ly * lx);
            }
    }
    double trace = gram[0][0] + gram[1][1] + gram[2][2];
    auto inv = inverse(gram);
    if (!inv || trace <= 0) return std::nullopt;
    double condition = trace * (std::abs((*inv)[0][0]) + std::abs((*inv)[1][1]) + std::abs((*inv)[2][2]));
    if (!(condition <= 1e6)) return std::nullopt;
    M3 leastSquares = cross * *inv;
    auto solve = [&](double anchor) -> std::optional<M3> {
        M3 g = gram, c = cross;
        for (int i = 0; i < 3; i++) {
            for (int j = 0; j < 3; j++) {
                g[i][j] += anchor;
                c[i][j] += anchor;
            }
            g[i][i] += trace * 1e-4;
            c[i][i] += trace * 1e-4;
        }
        auto i = inverse(g);
        if (!i) return std::nullopt;
        return c * *i;
    };
    auto matrix = solve(0);
    if (!matrix) return std::nullopt;
    if (neutralTint(*matrix) <= maxTint) {
        if (!isPlausible(*matrix)) return std::nullopt;
        return std::make_pair(*matrix, leastSquares);
    }
    for (double share = 1.0 / 16; share <= 8; share *= 2) {
        auto m = solve(share * trace / 3);
        if (m && isPlausible(*m) && neutralTint(*m) <= maxTint) return std::make_pair(*m, leastSquares);
    }
    return std::nullopt;
}

static bool improvesColor(const Pairs &pairs, const M3 &matrix, const M3 &other) {
    if (!isPlausible(other) || neutralTint(other) > maxTint) return false;
    double before = 0, after = 0;
    for (size_t i = 0; i < pairs.size(); i += 3) {
        V3 x = pairs[i].first, y = pairs[i].second;
        double lx = luma(x), ly = luma(y);
        for (int c = 0; c < 3; c++) {
            x[c] /= lx;
            y[c] /= ly;
        }
        V3 a = matrix * x, b = other * x;
        for (int c = 0; c < 3; c++) {
            before += std::pow(a[c] - y[c], 2);
            after += std::pow(b[c] - y[c], 2);
        }
    }
    return after < before * 0.7;
}

static std::optional<HueSat> fitHueSat(const Pairs &pairs, const M3 &matrix) {
    struct Entry { double hue, sat, value, shift, scale; };
    std::vector<std::vector<Entry>> bins(hues);
    size_t count = 0;
    const double step = 360.0 / hues, kernelHue = 2.5, kernelSat = 0.15, kernelValue = 0.12;
    for (size_t i = 0; i < pairs.size(); i++) {
        if (i % 3 == 0) continue;
        V3 p = toPro() * (matrix * pairs[i].first);
        auto a = hueSaturation(p), b = hueSaturation(toPro() * pairs[i].second);
        if (!a || !b || (*a)[1] < 0.08 || (*b)[1] < 0.02) continue;
        double shift = clamp(wrap((*b)[0] - (*a)[0] + 180, 360) - 180, -30, 30);
        Entry e{(*a)[0], std::min((*a)[1], 1.0), encode(std::min(std::max({p[0], p[1], p[2]}), 1.0)), shift,
                clamp(std::log((*b)[1] / (*a)[1]), -0.7, 0.7)};
        bins[std::min(int(wrap(e.hue, 360) / step), hues - 1)].push_back(e);
        count++;
    }
    if (count < 64) return std::nullopt;
    HueSat table;
    table.data.assign(vals * hues * sats, {0, 1});
    int reach = int(std::ceil(4 * kernelHue / step)) + 1;
    for (int v = 0; v < vals; v++)
        for (int h = 0; h < hues; h++)
            for (int s = 1; s < sats; s++) {
                double weight = 0, shift = 0, scale = 0;
                for (int o = -reach; o <= reach; o++)
                    for (auto &e : bins[(h + 2 * hues + o) % hues]) {
                        double d = wrap(e.hue - h * step + 180, 360) - 180;
                        if (std::abs(d) > 4 * kernelHue) continue;
                        double d2 = std::pow(d / kernelHue, 2) + std::pow((e.sat - double(s) / (sats - 1)) / kernelSat, 2)
                                  + std::pow((e.value - double(v) / (vals - 1)) / kernelValue, 2);
                        double k = std::exp(-0.5 * d2) * e.sat;
                        weight += k;
                        shift += k * e.shift;
                        scale += k * e.scale;
                    }
                // Few samples pull towards no change.
                if (weight > 0) table.data[(v * hues + h) * sats + s] = {shift / (weight + 5), std::exp(scale / (weight + 5))};
            }
    return table;
}

static std::optional<Tone> fitChroma(const Pairs &pairs, const Look &look) {
    ToneMap tone = ToneMap::camera(look.tone);
    auto chroma = [](const V3 &p) {
        double y = luma(p), sum = 0;
        if (!(y > 0)) return -1.0;
        for (double v : p) sum += std::pow(v / y - 1, 2);
        return std::sqrt(sum);
    };
    std::vector<std::array<double, 3>> samples;
    for (size_t i = 0; i < pairs.size(); i++) {
        if (i % 3 == 0) continue;
        V3 p = displayed(look.color(pairs[i].first), tone);
        double a = chroma(p), b = chroma(pairs[i].second);
        if (a > 0.05 && b >= 0) samples.push_back({luma(p), a, clamp(std::log(std::max(b, 1e-3) / a), std::log(0.05), std::log(2.5))});
    }
    if (samples.size() < 64) return std::nullopt;
    Tone fitted = look.tone;
    for (int j = 0; j < chromaCount; j++) {
        double weight = 0, sum = 0;
        for (auto &s : samples) {
            double k = std::exp(-0.5 * std::pow((s[0] - double(j) / (chromaCount - 1)) / 0.08, 2)) * s[1];
            weight += k;
            sum += k * s[2];
        }
        fitted.chroma[j] = std::exp(sum / (weight + 2));
    }
    ToneMap with = ToneMap::camera(fitted);
    double before = 0, after = 0;
    for (size_t i = 0; i < pairs.size(); i += 3) {
        V3 scene = look.color(pairs[i].first), a = displayed(scene, tone), b = displayed(scene, with);
        for (int c = 0; c < 3; c++) {
            before += std::pow(a[c] - pairs[i].second[c], 2);
            after += std::pow(b[c] - pairs[i].second[c], 2);
        }
    }
    if (!(after < before)) return std::nullopt;
    return fitted;
}

// MARK: The whole look

struct Error { double linear = 0, perceptual = 0; size_t count = 0; };
static void add(Error &e, const V3 &shown, const V3 &target) {
    for (int c = 0; c < 3; c++) {
        e.linear += std::pow(shown[c] - target[c], 2);
        e.perceptual += std::pow(gamma(shown[c]) - gamma(target[c]), 2);
        e.count++;
    }
}

/// Bright areas must not come out worse than with the plain curve.
static bool keepsHighlights(const Look &look, const Pairs &bright) {
    if (look.tone.knots[31][0] >= look.tone.knots[0][0] * 1.5) return true;
    ToneMap tone = ToneMap::camera(look.tone), plain = ToneMap::generic();
    Error a, b;
    for (auto &[x, y] : bright) {
        add(a, displayed(look.color(x), tone), y);
        add(b, displayed(x, plain), y);
    }
    return a.linear <= b.linear;
}

static std::optional<Look> fitLook(const Picture &sensor, const Picture &jpeg, const Pairs &highlights, ToneFit fit, bool avoidEdges) {
    Pairs pairs, bright;
    if (!collect(sensor, jpeg, 0.05, avoidEdges, pairs, bright)) return std::nullopt;
    ToneMap plain = ToneMap::generic();
    Error before;
    for (size_t i = 0; i < pairs.size(); i += 3) add(before, displayed(pairs[i].first, plain), pairs[i].second);
    auto misses = [&](const Error &e) {
        return e.count == 0 || e.linear >= before.linear * 0.7 || e.linear / e.count > 0.01;
    };
    using Scored = std::pair<Error, Look>;
    auto complete = [&](Look look) -> std::optional<Scored> {
        if (auto tone = fitChroma(bright, look)) look.tone = *tone;
        if (!keepsHighlights(look, highlights)) return std::nullopt;
        ToneMap tone = ToneMap::camera(look.tone);
        Error e;
        for (size_t i = 0; i < pairs.size(); i += 3) add(e, displayed(look.color(pairs[i].first), tone), pairs[i].second);
        if (!std::isfinite(e.linear) || !std::isfinite(e.perceptual)) return std::nullopt;
        return Scored{e, look};
    };
    auto withMatrix = [&](const M3 &matrix) -> std::optional<Look> {
        std::optional<Scored> best;
        for (auto &table : {fitHueSat(pairs, matrix), std::optional<HueSat>()}) {
            Look look;
            look.matrix = matrix;
            look.table = table;
            auto tones = chooseTone(fit, pairs, sensor, jpeg, avoidEdges, [&](const V3 &x) { return look.color(x); });
            if (!tones) continue;
            look.tone = tones->first;
            auto scored = complete(look);
            if (tones->second && (!scored || misses(scored->first))) {
                look.tone = *tones->second;
                auto other = complete(look);
                if (other && !misses(other->first)) scored = other;
            }
            if (scored && (!best || scored->first.perceptual < best->first.perceptual)) best = scored;
        }
        if (!best || misses(best->first)) return std::nullopt;
        return best->second;
    };
    auto matrices = fitMatrix(pairs);
    if (!matrices) return std::nullopt;
    auto ridge = withMatrix(matrices->first);
    if (!ridge || !improvesColor(pairs, matrices->first, matrices->second)) return ridge;
    auto other = withMatrix(matrices->second);
    if (!other) return ridge;
    auto colorError = [&](const Look &look) {
        ToneMap tone = ToneMap::camera(look.tone);
        double sum = 0;
        for (size_t i = 0; i < pairs.size(); i += 3) {
            V3 a = oklab(displayed(look.color(pairs[i].first), tone)), b = oklab(pairs[i].second);
            sum += std::pow(a[1] - b[1], 2) + std::pow(a[2] - b[2], 2);
        }
        return sum;
    };
    return colorError(*other) < colorError(*ridge) ? other : ridge;
}

/// For photos with little colour. Half of a matrix, and the tone curve.
static std::optional<Look> fitPartial(const Picture &sensor, const Picture &jpeg, const Pairs &highlights, bool avoidEdges) {
    Pairs pairs, bright;
    if (!collect(sensor, jpeg, 0.005, avoidEdges, pairs, bright)) return std::nullopt;
    Samples lumas;
    size_t colored = 0;
    for (auto &[x, y] : pairs) {
        lumas.push_back({luma(x), luma(y)});
        colored += *std::max_element(y.begin(), y.end()) - *std::min_element(y.begin(), y.end()) > 0.05;
    }
    if (rankCorrelation(lumas) < 0.5) return std::nullopt;
    Look look;
    if (colored >= pairs.size() / 20)
        if (auto m = fitMatrix(pairs))
            for (int r = 0; r < 3; r++)
                for (int c = 0; c < 3; c++) look.matrix[r][c] = (identity[r][c] + m->first[r][c]) / 2;
    auto tones = chooseTone(ToneFit::quantile, pairs, sensor, jpeg, avoidEdges, [&](const V3 &x) { return look.matrix * x; });
    if (!tones) return std::nullopt;
    ToneMap plain = ToneMap::generic();
    for (auto &choice : {std::optional<Tone>(tones->first), tones->second}) {
        if (!choice) continue;
        look.tone = *choice;
        if (auto tone = fitChroma(bright, look)) look.tone = *tone;
        if (!keepsHighlights(look, highlights)) continue;
        ToneMap tone = ToneMap::camera(look.tone);
        Error before, after;
        for (size_t i = 0; i < pairs.size(); i += 3) {
            add(before, displayed(pairs[i].first, plain), pairs[i].second);
            add(after, displayed(look.color(pairs[i].first), tone), pairs[i].second);
        }
        if (after.linear < before.linear * 0.7 && after.perceptual < before.perceptual * 0.7) return look;
    }
    return std::nullopt;
}

/// Makes the curve smooth enough for strong edits.
static Tone smoothed(const Tone &tone) {
    auto rebuild = [&](const Knots &k, const Tone &otherwise) {
        auto t = Tone::make(k);
        if (!t) return otherwise;
        t->chroma = tone.chroma;
        return *t;
    };
    auto limited = limitElasticity(tone.knots, {});
    Tone result = limited ? rebuild(*limited, tone) : tone;
    Knots k = result.knots;
    std::array<double, 32> u, v;
    for (int i = 0; i < 32; i++) {
        u[i] = std::log(k[i][0]);
        v[i] = logLevel(k, i);
    }
    auto slope = [&](int a, int b) { return (v[b] - v[a]) / (u[b] - u[a]); };
    auto level = [&](int a, int b) {
        double va = v[a], vb = v[b];
        for (int j = a; j <= b; j++) v[j] = va + (vb - va) * (u[j] - u[a]) / (u[b] - u[a]);
    };
    // Spread what is still too steep.
    for (int round = 0; round < 32; round++) {
        int worst = -1;
        double most = maxElasticity + 1e-9;
        for (int i = 0; i < 31; i++)
            if (slope(i, i + 1) > most) {
                most = slope(i, i + 1);
                worst = i;
            }
        if (worst < 0) break;
        int lo = worst, hi = worst + 1;
        while (slope(lo, hi) > maxElasticity && (lo > 0 || hi < 31)) {
            if (lo > 0) lo--;
            if (hi < 31 && slope(lo, hi) > maxElasticity) hi++;
        }
        level(lo, hi);
    }
    // Flatten short steps that are much steeper than what is around them.
    for (int round = 0; round < 64; round++) {
        int from = -1, to = -1;
        double most = -inf;
        for (int a = 1; a < 30; a++)
            for (int b = a + 1; b < 31 && u[b] - u[a] <= std::log(2); b++) {
                double run = slope(a, b), flank = std::max(slope(a - 1, a), slope(b, b + 1));
                if (run - flank > 1 && run > 2 * flank && run - flank >= most) {
                    most = run - flank;
                    from = a;
                    to = b;
                }
            }
        if (from < 0) break;
        level(from - 1, to + 1);
    }
    double previous = 0;
    for (int i = 0; i < 32; i++) previous = k[i][1] = std::max(std::exp(v[i]) - black, previous);
    return rebuild(k, result);
}

/// Mean over areas.
static Picture resized(const float *rgba, int w, int h, int tw, int th) {
    Picture out{tw, th, std::vector<V3>(size_t(tw) * th)};
    for (int y = 0; y < th; y++)
        for (int x = 0; x < tw; x++) {
            double x0 = double(x) * w / tw, x1 = double(x + 1) * w / tw, y0 = double(y) * h / th, y1 = double(y + 1) * h / th;
            V3 sum{};
            double weight = 0;
            for (int j = int(y0); j < std::min(h, int(std::ceil(y1))); j++)
                for (int i = int(x0); i < std::min(w, int(std::ceil(x1))); i++) {
                    double a = (std::min(x1, i + 1.0) - std::max(x0, double(i))) * (std::min(y1, j + 1.0) - std::max(y0, double(j)));
                    for (int c = 0; c < 3; c++) sum[c] += a * rgba[(size_t(j) * w + i) * 4 + c];
                    weight += a;
                }
            for (double &v : sum) v /= weight;
            out.data[size_t(y) * tw + x] = sum;
        }
    return out;
}

static std::optional<Look> fit(const float *sensorRGBA, int w, int h, const float *jpegRGBA, int jw, int jh) {
    if (w < 16 || h < 16 || jw < 16 || jh < 16 || std::abs(double(jw) / jh / (double(w) / h) - 1) > 0.02) return std::nullopt;
    double scale = 96.0 / std::max(w, h);
    int tw = std::max(1, int(std::lround(w * scale))), th = std::max(1, int(std::lround(h * scale)));
    Picture sensor = resized(sensorRGBA, w, h, tw, th), jpeg = resized(jpegRGBA, jw, jh, tw, th);
    Pairs highlights;
    for (size_t i = 0; i < sensor.data.size(); i++)
        if (positive(sensor.data[i]) && positive(jpeg.data[i]) && luma(jpeg.data[i]) >= 0.85)
            highlights.push_back({sensor.data[i], jpeg.data[i]});
    // Pixels at the limit of the sensor have no true colour.
    Picture unclipped = sensor;
    for (size_t i = 0; i < size_t(w) * h; i++) {
        const float *p = sensorRGBA + i * 4;
        if (std::max({p[0], p[1], p[2]}) < 0.99f) continue;
        size_t x = (i % w) * tw / w, y = (i / w) * th / h;
        unclipped.data[y * tw + x].fill(std::nan(""));
    }
    auto search = [&](const Picture &from) -> std::optional<Look> {
        for (auto f : {ToneFit::quantile, ToneFit::conditionalMedian})
            for (bool avoid : {false, true})
                if (auto l = fitLook(from, jpeg, highlights, f, avoid)) return l;
        return std::nullopt;
    };
    auto look = search(unclipped);
    if (!look) look = search(sensor);
    for (bool avoid : {false, true})
        if (!look) look = fitPartial(unclipped, jpeg, highlights, avoid);
    if (look) look->tone = smoothed(look->tone);
    return look;
}

}  // namespace look

using namespace look;

static Look unpack(const look_camera *in) {
    Look l;
    for (int i = 0; i < 9; i++) l.matrix[i / 3][i % 3] = in->matrix[i];
    for (int i = 0; i < 64; i++) l.tone.knots[i / 2][i % 2] = in->knots[i];
    for (int i = 0; i < 8; i++) l.tone.chroma[i] = in->chroma[i];
    if (in->has_table) {
        HueSat t;
        for (int i = 0; i < 3600; i += 2) t.data.push_back({in->table[i], in->table[i + 1]});
        l.table = t;
    }
    return l;
}

void look_fit(const float *sensor, int w, int h, const float *jpeg, int jw, int jh, look_camera *out) {
    auto found = jpeg ? fit(sensor, w, h, jpeg, jw, jh) : std::nullopt;
    Look l;
    l.tone = defaultTone();
    if (found) l = *found;
    for (int i = 0; i < 9; i++) out->matrix[i] = float(l.matrix[i / 3][i % 3]);
    for (int i = 0; i < 64; i++) out->knots[i] = float(l.tone.knots[i / 2][i % 2]);
    for (int i = 0; i < 8; i++) out->chroma[i] = float(l.tone.chroma[i]);
    for (int i = 0; i < 3600; i++) out->table[i] = l.table ? float(l.table->data[i / 2][i % 2]) : float(i % 2);
    out->has_table = l.table ? 1 : 0;
    out->is_fitted = found ? 1 : 0;
}

void look_apply(const look_camera *camera, float *pixels, int count) {
    Look l = unpack(camera);
    for (int i = 0; i < count; i++) {
        float *p = pixels + size_t(i) * 4;
        V3 c = l.color({p[0], p[1], p[2]});
        for (int k = 0; k < 3; k++) p[k] = float(c[k]);
    }
}
