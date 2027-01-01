// Maps of local brightness. Ported from LightCraft (local planes) and modified to work on a small copy.
#include "include/look.h"
#include "support.h"

namespace look {

struct Plane {
    int w, h;
    std::vector<float> v;
    Plane(int w, int h) : w(w), h(h), v(size_t(w) * h) {}
};

/// Running mean over 2r + 1 values. The last value repeats beyond the edge.
static void box(const float *in, float *out, int n, int stride, int lanes, int r) {
    std::vector<double> sum(lanes, 0);
    auto at = [&](int i) { return in + size_t(std::min(std::max(i, 0), n - 1)) * stride; };
    for (int i = -r; i <= r; i++)
        for (int l = 0; l < lanes; l++) sum[l] += at(i)[l];
    const double k = 1.0 / (2 * r + 1);
    for (int i = 0; i < n; i++) {
        const float *add = at(i + r + 1), *drop = at(i - r);
        float *o = out + size_t(i) * stride;
        for (int l = 0; l < lanes; l++) {
            o[l] = float(sum[l] * k);
            sum[l] += add[l] - drop[l];
        }
    }
}

/// Close to a Gaussian, from three means.
static Plane blur(Plane p, double sigma) {
    int low = int(std::floor(std::sqrt(4 * sigma * sigma + 1)));
    if (low % 2 == 0) low--;
    int count = int(std::lround((12 * sigma * sigma - 3.0 * low * low - 12.0 * low - 9) / (-4.0 * low - 4)));
    Plane q(p.w, p.h);
    for (int pass = 0; pass < 3; pass++) {
        int r = ((pass < count ? low : low + 2) - 1) / 2;
        if (r <= 0) continue;
        for (int y = 0; y < p.h; y++) box(&p.v[size_t(y) * p.w], &q.v[size_t(y) * p.w], p.w, 1, 1, r);
        box(q.v.data(), p.v.data(), p.h, p.w, p.w, r);
    }
    return p;
}

static Plane transposed(const Plane &p) {
    Plane q(p.h, p.w);
    for (int y = 0; y < p.h; y++)
        for (int x = 0; x < p.w; x++) q.v[size_t(x) * p.h + y] = p.v[size_t(y) * p.w + x];
    return q;
}

/// Median of each row, then of each column.
static Plane median(Plane p, int r) {
    std::vector<float> window(2 * r + 1);
    for (int pass = 0; pass < 2; pass++) {
        Plane q(p.w, p.h);
        for (int y = 0; y < p.h; y++) {
            const float *row = &p.v[size_t(y) * p.w];
            for (int x = 0; x < p.w; x++) {
                if (r == 1) {
                    float a = row[std::max(x - 1, 0)], b = row[x], c = row[std::min(x + 1, p.w - 1)];
                    q.v[size_t(y) * p.w + x] = std::max(std::min(a, b), std::min(std::max(a, b), c));
                    continue;
                }
                for (int i = -r; i <= r; i++) window[i + r] = row[std::min(std::max(x + i, 0), p.w - 1)];
                std::nth_element(window.begin(), window.begin() + r, window.end());
                q.v[size_t(y) * p.w + x] = window[r];
            }
        }
        p = transposed(q);
    }
    return p;
}

static Plane third(const Plane &p) {
    Plane q((p.w + 2) / 3, (p.h + 2) / 3);
    for (int y = 0; y < q.h; y++)
        for (int x = 0; x < q.w; x++) {
            float sum = 0;
            int n = 0;
            for (int b = y * 3; b < std::min(p.h, y * 3 + 3); b++)
                for (int a = x * 3; a < std::min(p.w, x * 3 + 3); a++, n++) sum += p.v[size_t(b) * p.w + a];
            q.v[size_t(y) * q.w + x] = sum / n;
        }
    return q;
}

static Plane enlarged(const Plane &p, int w, int h) {
    Plane q(w, h);
    for (int y = 0; y < h; y++) {
        float fy = std::min(std::max((y + 0.5f) * p.h / h - 0.5f, 0.0f), float(p.h - 1));
        int y0 = std::min(int(fy), std::max(p.h - 2, 0)), y1 = std::min(y0 + 1, p.h - 1);
        for (int x = 0; x < w; x++) {
            float fx = std::min(std::max((x + 0.5f) * p.w / w - 0.5f, 0.0f), float(p.w - 1));
            int x0 = std::min(int(fx), std::max(p.w - 2, 0)), x1 = std::min(x0 + 1, p.w - 1);
            auto at = [&](int a, int b) { return p.v[size_t(b) * p.w + a]; };
            float top = at(x0, y0) + (at(x1, y0) - at(x0, y0)) * (fx - x0), low = at(x0, y1) + (at(x1, y1) - at(x0, y1)) * (fx - x0);
            q.v[size_t(y) * w + x] = top + (low - top) * (fy - y0);
        }
    }
    return q;
}

/// Slope and offset of a guided filter, after He et al.
static std::pair<Plane, Plane> guided(const Plane &p, double sigma, float edge) {
    Plane square = p;
    for (float &v : square.v) v *= v;
    Plane mean = blur(p, sigma);
    square = blur(std::move(square), sigma);
    for (size_t i = 0; i < p.v.size(); i++) {
        float variance = std::max(square.v[i] - mean.v[i] * mean.v[i], 0.0f);
        square.v[i] = variance / (variance + edge);
        mean.v[i] -= square.v[i] * mean.v[i];
    }
    return {blur(std::move(square), sigma), blur(std::move(mean), sigma)};
}

}  // namespace look

using namespace look;

void look_maps(const float *pixels, const float *m, int w, int h, float *tone, float *detail, look_range *range) {
    Plane light(w, h), dark(w, h);
    size_t n = light.v.size();
    for (size_t i = 0; i < n; i++) {
        const float *p = pixels + i * 4;
        float r = std::max(m[0] * p[0] + m[1] * p[1] + m[2] * p[2], 0.0f), g = std::max(m[3] * p[0] + m[4] * p[1] + m[5] * p[2], 0.0f);
        float b = std::max(m[6] * p[0] + m[7] * p[1] + m[8] * p[2], 0.0f);
        light.v[i] = std::log2(std::max(0.2627f * r + 0.6780f * g + 0.0593f * b, 1e-7f) / 0.18f);
        dark.v[i] = std::min({r, g, b});
    }
    double edge = std::max(w, h);
    int reach = std::max(1, int(std::lround(0.0015 * edge)));
    // Fine lines are detail and not tone, but gaps between large areas stay.
    Plane near = median(light, reach), wide = enlarged(median(third(light), reach), w, h), calm = light;
    for (size_t i = 0; i < n; i++)
        calm.v[i] = std::min(std::max(light.v[i], std::min(near.v[i], wide.v[i])), std::max(near.v[i], wide.v[i]));
    auto area = guided(calm, std::max(0.015 * edge, 1.0), 0.35f);
    auto clarity = guided(light, std::max(0.012 * edge, 1.0), 0.8f);
    Plane texture = blur(light, std::max(0.0018 * edge, 0.6));
    dark = blur(std::move(dark), std::max(0.02 * edge, 1.0));
    for (size_t i = 0; i < n; i++) {
        float *t = tone + i * 4, *d = detail + i * 4;
        t[0] = area.first.v[i];
        t[1] = area.second.v[i];
        t[2] = near.v[i];
        t[3] = wide.v[i];
        d[0] = clarity.first.v[i];
        d[1] = clarity.second.v[i];
        d[2] = texture.v[i];
        d[3] = dark.v[i];
    }

    // Places that hold no light at all do not count.
    std::vector<float> lights, darks;
    for (size_t i = 0; i < n; i++) {
        float v = area.first.v[i] * calm.v[i] + area.second.v[i];
        if (v > -14) lights.push_back(v);
    }
    if (lights.empty()) lights.push_back(-14);
    for (size_t i = 0; i < n; i += 7) darks.push_back(dark.v[i]);
    auto at = [](std::vector<float> &v, double share) {
        size_t i = std::min(size_t(share), v.size() - 1);
        std::nth_element(v.begin(), v.begin() + i, v.end());
        return v[i];
    };
    range->low = at(lights, 0.02 * double(lights.size() - 1));
    range->high = at(lights, 0.99 * double(lights.size() - 1));
    range->airlight = std::max(at(darks, 0.995 * double(darks.size())), 0.05f);
}
