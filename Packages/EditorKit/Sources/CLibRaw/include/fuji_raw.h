// The only boundary between Swift and LibRaw.
#ifndef FUJI_RAW_H
#define FUJI_RAW_H
#include <stddef.h>
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    int width, height;          // after rotation
    int has_color_matrix;       // 0 means colours will be wrong
    int is_xtrans;
    int dynamic_range;          // 100, 200 or 400. 0 when unknown
    float brightness_ev;        // Fujifilm exposure compensation stored in the file
    float midpoint_shift;       // EV, how far the camera moved middle grey. 0 when unknown
    int film_mode;              // Fujifilm film simulation code, -1 when unknown
    char make[64], model[64];
} fuji_raw_info;

// Develops to linear Rec.2020, 16-bit RGBA, camera white balance, no tone curve.
// quality: 0 half size, 1 Markesteijn one pass, 3 Markesteijn three passes.
// On success *pixels must be released with fuji_raw_free. Returns 0 or a LibRaw error code.
int fuji_raw_develop(const char *path, int quality, uint16_t **pixels, fuji_raw_info *info);
void fuji_raw_free(uint16_t *pixels);
const char *fuji_raw_error(int code);
const char *fuji_raw_version(void);

#ifdef __cplusplus
}
#endif
#endif
