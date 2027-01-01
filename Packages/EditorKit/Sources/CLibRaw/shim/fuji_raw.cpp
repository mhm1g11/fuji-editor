#include "../include/fuji_raw.h"
#include "libraw/libraw.h"
#include <cstdio>
#include <cstdlib>
#include <memory>
#include <new>
#include <vector>

int fuji_raw_develop(const char *path, int quality, uint16_t **pixels, fuji_raw_info *info) {
    if (!path || !pixels || !info) return LIBRAW_UNSPECIFIED_ERROR;
    *pixels = nullptr;
    *info = fuji_raw_info{};
    try {
        // LibRaw's object is large, so it lives on the heap.
        std::unique_ptr<LibRaw> raw(new LibRaw);
        auto &p = raw->imgdata.params;
        p.output_color = 8;  // Rec.2020
        p.output_bps = 16;
        p.gamm[0] = p.gamm[1] = 1.0;
        p.no_auto_bright = 1;
        p.use_camera_wb = 1;
        p.half_size = quality == 0;
        p.user_qual = quality >= 3 ? 3 : 1;

        int rc = raw->open_file(path);
        if (rc != LIBRAW_SUCCESS) return rc;
        if ((rc = raw->unpack()) != LIBRAW_SUCCESS) return rc;

        const auto &id = raw->imgdata.idata;
        std::snprintf(info->make, sizeof info->make, "%s", id.make);
        std::snprintf(info->model, sizeof info->model, "%s", id.model);
        info->is_xtrans = id.filters == LIBRAW_XTRANS;
        for (int i = 0; i < 3 && !info->has_color_matrix; i++)
            for (int j = 0; j < 3; j++)
                if (raw->imgdata.color.cam_xyz[i][j] != 0.f) info->has_color_matrix = 1;
        const auto &fuji = raw->imgdata.makernotes.fuji;
        const unsigned dr = fuji.DevelopmentDynamicRange != 0xffff ? fuji.DevelopmentDynamicRange
                                                                    : fuji.AutoDynamicRange;
        info->dynamic_range = dr == 0xffff ? 0 : int(dr);
        if (fuji.BrightnessCompensation > -10.f && fuji.BrightnessCompensation < 10.f)
            info->brightness_ev = fuji.BrightnessCompensation;

        if (fuji.ExpoMidPointShift > -10.f && fuji.ExpoMidPointShift < 10.f)
            info->midpoint_shift = fuji.ExpoMidPointShift;
        info->film_mode = fuji.FilmMode == 0xffff ? -1 : int(fuji.FilmMode);

        if ((rc = raw->dcraw_process()) != LIBRAW_SUCCESS) return rc;
        int w = 0, h = 0, colors = 0, bps = 0;
        raw->get_mem_image_format(&w, &h, &colors, &bps);
        if (w <= 0 || h <= 0 || colors != 3 || bps != 16) return LIBRAW_UNSPECIFIED_ERROR;

        std::vector<uint16_t> rgb(size_t(w) * size_t(h) * 3);
        if ((rc = raw->copy_mem_image(rgb.data(), w * 6, 0)) != LIBRAW_SUCCESS) return rc;
        raw.reset();  // frees LibRaw's own image before the second copy

        auto *out = static_cast<uint16_t *>(std::malloc(size_t(w) * size_t(h) * 8));
        if (!out) return LIBRAW_UNSUFFICIENT_MEMORY;
        for (size_t i = 0, n = size_t(w) * size_t(h); i < n; i++) {
            out[i * 4] = rgb[i * 3];
            out[i * 4 + 1] = rgb[i * 3 + 1];
            out[i * 4 + 2] = rgb[i * 3 + 2];
            out[i * 4 + 3] = 65535;
        }
        info->width = w;
        info->height = h;
        *pixels = out;
        return LIBRAW_SUCCESS;
    } catch (const std::bad_alloc &) {
        return LIBRAW_UNSUFFICIENT_MEMORY;
    } catch (...) {
        return LIBRAW_UNSPECIFIED_ERROR;
    }
}

void fuji_raw_free(uint16_t *pixels) { std::free(pixels); }
const char *fuji_raw_error(int code) { return LibRaw::strerror(code); }
const char *fuji_raw_version(void) { return LibRaw::version(); }
