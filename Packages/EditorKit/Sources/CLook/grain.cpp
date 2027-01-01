// Film grain from layers of random crystals. Ported from LightCraft (crystal grain) and modified.
#include "include/look.h"
#include "support.h"
#include <numeric>
#include <thread>

namespace look {

static uint32_t mix(uint32_t x) {
    x ^= x >> 16;
    x *= 0x7feb352d;
    x ^= x >> 15;
    x *= 0x846ca68b;
    return x ^ (x >> 16);
}
static uint32_t hash(uint32_t a, uint32_t b, uint32_t c, uint32_t d) {
    return mix(mix(mix(mix(a ^ 0x9e3779b9) ^ b) ^ (c * 0x85ebca6b)) ^ (d * 0xc2b2ae35));
}
static double unit(uint32_t h) { return (h + 0.5) / 4294967296.0; }
struct Stream {
    uint32_t state;
    uint32_t next() { return mix(state += 0x9e3779b9); }
};

static double interpolate(std::initializer_list<std::array<double, 2>> knots, double x) {
    auto previous = *knots.begin();
    if (x <= previous[0]) return previous[1];
    for (auto &k : knots) {
        if (x <= k[0] && k[0] > previous[0]) return previous[1] + (k[1] - previous[1]) * (x - previous[0]) / (k[0] - previous[0]);
        previous = k;
    }
    return previous[1];
}

/// Inverse of the normal distribution, after Acklam.
static double quantile(double p) {
    const double a[] = {-39.69683028665376, 220.9460984245205, -275.9285104469687, 138.357751867269, -30.66479806614716, 2.506628277459239};
    const double b[] = {-54.47609879822406, 161.5858368580409, -155.6989798598866, 66.80131188771972, -13.28068155288572, 1};
    const double c[] = {-0.007784894002430293, -0.3223964580411365, -2.400758277161838, -2.549732539343734, 4.374664141464968, 2.938163982698783};
    const double d[] = {0.007784695709041462, 0.3224671290700398, 2.445134137142996, 3.754408661907416, 1};
    auto poly = [](const double *k, int n, double x) {
        double v = 0;
        for (int i = 0; i < n; i++) v = v * x + k[i];
        return v;
    };
    if (p > 0.5) return -quantile(1 - p);
    if (p < 0.02425) {
        double q = std::sqrt(-2 * std::log(p));
        return poly(c, 6, q) / poly(d, 5, q);
    }
    double q = p - 0.5;
    return poly(a, 6, q * q) * q / poly(b, 6, q * q);
}

/// One layer holds many copies of one polygon and covers half of the area.
struct Layer {
    std::vector<std::array<double, 2>> left, right;  // edges as x = a + b y
    double y0 = inf, y1 = -inf, r, density;
    uint32_t index;

    Layer(uint32_t index, double width, double spread, double z) : index(index) {
        auto h = [&](uint32_t k) { return unit(hash(0, index, k, 0x51ed)); };
        int n = int(clamp(std::round(4.5 + std::sqrt(-2 * std::log(h(1))) * std::cos(2 * pi * h(2))), 3, 8));
        double turn = 2 * pi * h(3);
        r = std::max(width, 0.05) * std::exp(spread * clamp(z, -2.5, 2.5));
        density = std::log(2) / std::max(0.5 * n * r * r * std::sin(2 * pi / n), 1e-9);
        for (int k = 0; k < n; k++) {
            double a = turn + 2 * pi * k / n, b = turn + 2 * pi * (k + 1) / n;
            double xa = r * std::cos(a), ya = r * std::sin(a), dy = r * std::sin(b) - ya;
            y0 = std::min(y0, ya);
            y1 = std::max(y1, ya);
            if (std::abs(dy) < 1e-12) continue;
            double slope = (r * std::cos(b) - xa) / dy;
            (dy > 0 ? right : left).push_back({xa - slope * ya, slope});
        }
    }

    void draw(int t, std::vector<uint8_t> &cover) const {
        if (2 * r < 1.5) {
            // Smaller than a cell, so every cell is on or off by chance.
            for (int y = 0; y < t; y++) {
                Stream bits{hash(0, index, uint32_t(y), 0xb175)};
                uint32_t word = 0;
                for (int x = 0; x < t; x++) {
                    if (x % 32 == 0) word = bits.next();
                    cover[size_t(y) * t + x] = word >> (x % 32) & 1;
                }
            }
            return;
        }
        int m = int(clamp(std::floor(t / std::max(4 * r, 16.0)), 1, t));
        double cell = double(t) / m, mean = density * cell * cell;
        std::vector<double> chances;
        double p = std::exp(-mean), sum = p;
        for (int k = 1; k < 512; k++) {
            chances.push_back(sum);
            if (sum >= 1 - 1e-12) break;
            sum += p *= mean / k;
        }
        for (int cy = 0; cy < m; cy++)
            for (int cx = 0; cx < m; cx++) {
                Stream h{hash(index << 20, uint32_t(cx), uint32_t(cy), 0xce11)};
                auto count = std::lower_bound(chances.begin(), chances.end(), unit(h.next())) - chances.begin();
                for (long k = 0; k < count; k++) {
                    double u = unit(h.next()), v = unit(h.next());
                    splat((cx + u) * cell, (cy + v) * cell, t, cover);
                }
            }
    }

    void splat(double px, double py, int t, std::vector<uint8_t> &cover) const {
        if (r <= 16) {
            px = std::floor(px * 16) / 16;
            py = std::floor(py * 16) / 16;
        }
        for (int j = int(std::ceil(py + y0 - 0.5)); j <= int(std::floor(py + y1 - 0.5)); j++) {
            double y = j + 0.5 - py, from = -inf, to = inf;
            for (auto &e : left) from = std::max(from, e[0] + e[1] * y);
            for (auto &e : right) to = std::min(to, e[0] + e[1] * y);
            int a = int(std::ceil(px + from - 0.5)), b = std::min(int(std::floor(px + to - 0.5)), a + t - 1);
            uint8_t *row = &cover[size_t((j % t + t) % t) * t];
            for (int i = a; i <= b; i++) row[(i % t + t) % t] = 1;
        }
    }
};

struct Crystals { double width, spread; int layers; };
static Crystals crystal(double size, double roughness) {
    return {interpolate({{0, 0.55}, {10, 1.39}, {25, 2.95}, {50, 5.17}, {75, 8.78}, {100, 12.38}}, size)
                * interpolate({{0, 0.734}, {50, 1}, {100, 1.422}}, roughness),
            std::hypot(0.1 + 0.6 * roughness / 100, 0.45),
            int(std::round(interpolate({{0, 16}, {25, 31}, {50, 54}, {100, 70}}, size)))};
}

}  // namespace look

using namespace look;

float look_grain_strength(float amount, float size, float roughness) {
    double d = roughness / 100.0 - 0.5;
    double levels = amount / 100.0 * std::exp(2.447 + 1.386 * std::exp(-size / 19.88)) * (1 - 0.084 * d + 1.6384 * d * d);
    double middle = 128.0 / 255;
    return float(levels / 255 / ((middle + 0.055) / 2.4 * (1 - decode(middle))));
}

int32_t look_grain(float size, float roughness, float *a, float *b) {
    auto shape = crystal(clamp(size, 0, 100), clamp(roughness, 0, 100));
    std::vector<uint32_t> order(shape.layers);
    std::iota(order.begin(), order.end(), 0);
    std::sort(order.begin(), order.end(), [](uint32_t x, uint32_t y) {
        return std::pair(hash(0, x, 0x5047, 0), x) < std::pair(hash(0, y, 0x5047, 0), y);
    });
    std::vector<double> z(shape.layers);
    for (int i = 0; i < shape.layers; i++) z[order[i]] = quantile((i + 0.5) / shape.layers);

    // Two tiles of different size repeat only after a very long way.
    float *outputs[2] = {a, b};
    const int edges[2] = {LOOK_GRAIN_A - 1, LOOK_GRAIN_B - 1};
    double variance[2] = {};
    auto make = [&](int which) {
        int t = edges[which];
        std::vector<uint8_t> count(size_t(t) * t), cover(count.size());
        for (int l = which; l < shape.layers; l += 2) {
            std::fill(cover.begin(), cover.end(), 0);
            Layer(uint32_t(l), shape.width, shape.spread, z[l]).draw(t, cover);
            for (size_t i = 0; i < count.size(); i++) count[i] += cover[i];
        }
        double mean = std::accumulate(count.begin(), count.end(), 0.0) / double(count.size());
        for (int y = 0; y + 1 < t; y += 2)
            for (int x = 0; x + 1 < t; x += 2) {
                const uint8_t *p = &count[size_t(y) * t + x];
                variance[which] += std::pow((p[0] + p[1] + p[t] + p[t + 1]) / 4.0 - mean, 2);
            }
        variance[which] /= double(t / 2) * (t / 2);
        std::vector<double> above(t + 1, 0);
        float *out = outputs[which];
        std::fill(out, out + t + 1, 0.0f);
        for (int y = 0; y < t; y++) {
            double row = 0;
            out += t + 1;
            out[0] = 0;
            for (int x = 0; x < t; x++) {
                row += count[size_t(y) * t + x] - mean;
                out[x + 1] = float(above[x + 1] += row);
            }
        }
    };
    std::thread other(make, 1);
    make(0);
    other.join();
    double k = 1 / std::sqrt(variance[0] + variance[1]);
    if (!std::isfinite(k)) return 0;
    for (int w = 0; w < 2; w++)
        for (size_t i = 0, n = size_t(edges[w] + 1) * (edges[w] + 1); i < n; i++) outputs[w][i] *= float(k);
    return 1;
}
