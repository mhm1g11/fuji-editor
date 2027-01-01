// Camera look, tables and maps for the render engine. Ported to C++ from LightCraft 0.24.0
// (its render process 28) and modified. See THIRD-PARTY-NOTICES.md.
#ifndef FUJI_LOOK_H
#define FUJI_LOOK_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Colour and tone that turn a linear decode into what the camera's own JPEG shows.
typedef struct {
    float matrix[9];       ///< Rows, linear Rec.2020.
    float knots[64];       ///< 32 pairs of scene light and display light.
    float chroma[8];       ///< Colour strength over display light.
    float table[3600];     ///< Hue shift and saturation scale by value, hue and saturation.
    int32_t has_table;
    int32_t is_fitted;     ///< 0 when this is the built-in default.
} look_camera;

/// Fits the look from a small decode and the camera's JPEG, both RGBA in linear Rec.2020.
/// Without a JPEG, or when no fit is good enough, the result is the default look.
void look_fit(const float *sensor, int width, int height, const float *jpeg, int jpeg_width, int jpeg_height,
              look_camera *out);
/// Applies the matrix and the table to RGBA pixels.
void look_apply(const look_camera *look, float *pixels, int count);

/// Facts about the whole photo.
typedef struct {
    float low, high;  ///< Dark and bright end of the large-area brightness, in stops from mid-grey.
    float airlight;   ///< Brightness of haze.
} look_range;

/// Maps of local brightness from RGBA pixels after the look, four values per pixel each.
/// `tone` holds slope, offset and the two medians of the large-area brightness.
/// `detail` holds slope and offset for Clarity, the blur for Texture, and the darkest channel for Dehaze.
void look_maps(const float *pixels, const float white_balance[9], int width, int height,
               float *tone, float *detail, look_range *range);

/// Moves the white from as shot, in rows. `warmer` is in mired.
void look_white_balance(float warmer, float tint, float out[9]);

/// Slider values, in the units of the sliders.
typedef struct {
    float contrast, whites, blacks;
    float mixer[24];       ///< Hue, saturation, luminance of red, orange, yellow, green, aqua, blue, purple, magenta.
    float calibration[6];  ///< Hue and saturation of red, green and blue.
    float regions[4];      ///< Curve sliders for shadows, darks, lights, highlights.
    const double *curves[4];  ///< Point curves for all channels, red, green and blue, as x and y.
    int32_t curve_counts[4];
    float grading[6];      ///< Hue in degrees and amount of shadows, midtones, highlights.
} look_settings;

/// Places in the table buffer that the shader reads.
enum {
    LOOK_TONE_COUNT = 4096,
    LOOK_LUT_COUNT = 1024,
    LOOK_TONE = 0,
    LOOK_CHROMA = LOOK_TONE + LOOK_TONE_COUNT,
    LOOK_LIGHT = LOOK_CHROMA + 8,
    LOOK_MIXER = LOOK_LIGHT + 2 * LOOK_LUT_COUNT,
    LOOK_CURVES = LOOK_MIXER + 9 * 3 * 72,          // red, green, blue, all
    LOOK_GRADING = LOOK_CURVES + 4 * LOOK_LUT_COUNT,  // for each wheel 2 tint, 65 share, 18 damping
    LOOK_TABLE_COUNT = LOOK_GRADING + 3 * 85,
};

/// Facts about the tables.
typedef struct {
    float calibration[9];
    float chroma_need[2];
    float light_weight[2];  ///< Share of the per-channel form of Contrast and Blacks. Below 0 means off.
    int32_t has_chroma, has_calibration, has_mixer, has_curves, wheel_count;
} look_facts;

/// Fills `LOOK_TABLE_COUNT` values.
void look_tables(const look_camera *look, const look_settings *settings, float *tables, look_facts *facts);

/// Row-major matrices between linear Rec.2020, linear ProPhoto and the cone space of Oklab.
void look_matrices(float to_prophoto[9], float from_prophoto[9], float to_lms[9], float from_lms[9]);
/// Hue of skin in Oklab, in radians.
float look_skin_hue(void);

enum { LOOK_GRAIN_A = 1281, LOOK_GRAIN_B = 1135 };
/// Draws the film grain for a size and roughness as two summed-area tables with these edge lengths. Returns 0 on failure.
int32_t look_grain(float size, float roughness, float *a, float *b);
/// Strength of the grain on encoded values.
float look_grain_strength(float amount, float size, float roughness);

/// Seven weights across a pixel and the gain for sharpening, at `scale` output pixels per source pixel.
void look_sharpening(float scale, float weights[7], float *gain);

#ifdef __cplusplus
}
#endif
#endif
