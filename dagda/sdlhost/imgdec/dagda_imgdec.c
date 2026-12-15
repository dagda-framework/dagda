/*
 * dagda_imgdec.c: narrow C ABI over Dagda's vendored single-file image
 * decoders (#344):
 *   - simplewebp.h  (WebP VP8, VP8L, VP8X+ALPH)
 *   - stb_image.h   (GIF still and animated, compiled with STBI_ONLY_GIF)
 *   - nanosvg.h + nanosvgrast.h (SVG parse and CPU rasterization)
 *
 * Every function is stateless and safe to call concurrently from async decode
 * worker threads. Buffers returned to Odin must be freed with dagda_imgdec_free.
 */

#include <limits.h>
#include <math.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#define SIMPLEWEBP_DISABLE_STDIO
#define SIMPLEWEBP_IMPLEMENTATION
#include "simplewebp.h"

#define STBI_NO_STDIO
#define STBI_NO_FAILURE_STRINGS
#define STBI_ONLY_GIF
#define STB_IMAGE_STATIC
#define STB_IMAGE_IMPLEMENTATION
#include "stb_image.h"

#define NANOSVG_IMPLEMENTATION
#include "nanosvg.h"

#define NANOSVGRAST_IMPLEMENTATION
#include "nanosvgrast.h"

/* Cap decoded image dimensions to avoid pathological allocations. */
#define DAGDA_IMGDEC_MAX_DIM 16384
#define DAGDA_IMGDEC_MAX_PIXELS ((size_t)16384 * (size_t)16384)

void dagda_imgdec_free(void *ptr) {
    free(ptr);
}

/*
 * Decode a single still WebP image (VP8, VP8L, or VP8X+ALPH) to straight-alpha
 * RGBA8. Returns heap-allocated buffer of (*out_w) * (*out_h) * 4 bytes, or
 * NULL on failure.
 */
uint8_t *dagda_webp_decode(const uint8_t *data, size_t len, int *out_w, int *out_h) {
    if (!data || len < 12 || !out_w || !out_h) {
        return NULL;
    }
    *out_w = 0;
    *out_h = 0;

    simplewebp *webp = NULL;
    if (simplewebp_load_from_memory((void *)data, len, NULL, &webp) != SIMPLEWEBP_NO_ERROR || !webp) {
        return NULL;
    }
    size_t w = 0, h = 0;
    simplewebp_get_dimensions(webp, &w, &h);
    if (w == 0 || h == 0 || w > DAGDA_IMGDEC_MAX_DIM || h > DAGDA_IMGDEC_MAX_DIM || w > DAGDA_IMGDEC_MAX_PIXELS / h) {
        simplewebp_unload(webp);
        return NULL;
    }
    size_t nbytes = w * h * 4;
    uint8_t *rgba = (uint8_t *)malloc(nbytes);
    if (!rgba) {
        simplewebp_unload(webp);
        return NULL;
    }
    if (simplewebp_decode(webp, rgba, NULL) != SIMPLEWEBP_NO_ERROR) {
        free(rgba);
        simplewebp_unload(webp);
        return NULL;
    }
    simplewebp_unload(webp);
    *out_w = (int)w;
    *out_h = (int)h;
    return rgba;
}

/*
 * Decode a still or animated GIF to tightly packed RGBA8 frames
 * ((*out_w) * (*out_h) * 4 * (*out_frames) bytes) and an array of *out_frames
 * int delays in milliseconds. Both returned buffers must be freed with
 * dagda_imgdec_free. Returns NULL on failure.
 */
uint8_t *dagda_gif_decode(
    const uint8_t *data,
    size_t len,
    int *out_w,
    int *out_h,
    int *out_frames,
    int **out_delays_ms
) {
    if (!data || len == 0 || len > (size_t)INT_MAX || !out_w || !out_h || !out_frames || !out_delays_ms) {
        return NULL;
    }
    *out_w = 0;
    *out_h = 0;
    *out_frames = 0;
    *out_delays_ms = NULL;

    int w = 0, h = 0, frames = 0, comp = 0;
    int *delays = NULL;
    stbi_uc *rgba = stbi_load_gif_from_memory(data, (int)len, &delays, &w, &h, &frames, &comp, 4);
    if (!rgba) {
        free(delays);
        return NULL;
    }
    if (w <= 0 || h <= 0 || frames <= 0 || w > DAGDA_IMGDEC_MAX_DIM || h > DAGDA_IMGDEC_MAX_DIM) {
        free(rgba);
        free(delays);
        return NULL;
    }
    *out_w = w;
    *out_h = h;
    *out_frames = frames;
    *out_delays_ms = delays;
    return (uint8_t *)rgba;
}

static NSVGimage *dagda_svg_parse_copy(const uint8_t *data, size_t len) {
    if (!data || len == 0 || len > (size_t)(64 * 1024 * 1024)) {
        return NULL;
    }
    /* Quick sanity check: must contain "<svg" (case-insensitive) to reject binary garbage. */
    int has_svg = 0;
    for (size_t i = 0; i + 4 <= len; i++) {
        if (data[i] == '<' &&
            (data[i + 1] == 's' || data[i + 1] == 'S') &&
            (data[i + 2] == 'v' || data[i + 2] == 'V') &&
            (data[i + 3] == 'g' || data[i + 3] == 'G')) {
            has_svg = 1;
            break;
        }
    }
    if (!has_svg) {
        return NULL;
    }
    char *copy = (char *)malloc(len + 1);
    if (!copy) {
        return NULL;
    }
    memcpy(copy, data, len);
    copy[len] = '\0';
    NSVGimage *img = nsvgParse(copy, "px", 96.0f);
    free(copy);
    if (!img) {
        return NULL;
    }
    if (!img->shapes || !(img->width > 0.0f) || !(img->height > 0.0f)) {
        nsvgDelete(img);
        return NULL;
    }
    return img;
}

/*
 * Parse and validate an SVG document, returning its intrinsic size in logical
 * points (px at 96 dpi). Returns 1 on success, 0 on invalid/empty SVG.
 */
int dagda_svg_measure(const uint8_t *data, size_t len, float *out_w, float *out_h) {
    if (!out_w || !out_h) {
        return 0;
    }
    *out_w = 0.0f;
    *out_h = 0.0f;
    NSVGimage *img = dagda_svg_parse_copy(data, len);
    if (!img) {
        return 0;
    }
    *out_w = img->width;
    *out_h = img->height;
    nsvgDelete(img);
    return 1;
}

static void dagda_svg_apply_tint(NSVGimage *img, uint8_t r, uint8_t g, uint8_t b, uint8_t a) {
    unsigned int rgb = NSVG_RGB(r, g, b);
    float alpha = (float)a / 255.0f;
    for (NSVGshape *s = img->shapes; s != NULL; s = s->next) {
        if (s->fill.type != NSVG_PAINT_NONE) {
            unsigned int fill_a = 0xFF000000u;
            if (s->fill.type == NSVG_PAINT_COLOR) {
                fill_a = s->fill.color & 0xFF000000u;
            } else if (s->fill.type == NSVG_PAINT_LINEAR_GRADIENT || s->fill.type == NSVG_PAINT_RADIAL_GRADIENT) {
                free(s->fill.gradient);
                s->fill.gradient = NULL;
            }
            s->fill.type = NSVG_PAINT_COLOR;
            s->fill.color = rgb | fill_a;
        }
        if (s->stroke.type != NSVG_PAINT_NONE) {
            unsigned int stroke_a = 0xFF000000u;
            if (s->stroke.type == NSVG_PAINT_COLOR) {
                stroke_a = s->stroke.color & 0xFF000000u;
            } else if (s->stroke.type == NSVG_PAINT_LINEAR_GRADIENT || s->stroke.type == NSVG_PAINT_RADIAL_GRADIENT) {
                free(s->stroke.gradient);
                s->stroke.gradient = NULL;
            }
            s->stroke.type = NSVG_PAINT_COLOR;
            s->stroke.color = rgb | stroke_a;
        }
        s->opacity *= alpha;
    }
}

static void dagda_svg_scale_nonuniform(NSVGimage *img, float sx, float sy) {
    float s_avg = sqrtf(sx * sy);
    img->width *= sx;
    img->height *= sy;
    for (NSVGshape *s = img->shapes; s != NULL; s = s->next) {
        s->bounds[0] *= sx;
        s->bounds[1] *= sy;
        s->bounds[2] *= sx;
        s->bounds[3] *= sy;
        s->strokeWidth *= s_avg;
        for (int i = 0; i < s->strokeDashCount; i++) {
            s->strokeDashArray[i] *= s_avg;
        }
        s->strokeDashOffset *= s_avg;
        if (s->fill.type == NSVG_PAINT_LINEAR_GRADIENT || s->fill.type == NSVG_PAINT_RADIAL_GRADIENT) {
            if (s->fill.gradient) {
                /* xform maps pixel space to gradient space; invert scaling on inputs. */
                s->fill.gradient->xform[0] /= sx;
                s->fill.gradient->xform[1] /= sx;
                s->fill.gradient->xform[2] /= sy;
                s->fill.gradient->xform[3] /= sy;
            }
        }
        if (s->stroke.type == NSVG_PAINT_LINEAR_GRADIENT || s->stroke.type == NSVG_PAINT_RADIAL_GRADIENT) {
            if (s->stroke.gradient) {
                s->stroke.gradient->xform[0] /= sx;
                s->stroke.gradient->xform[1] /= sx;
                s->stroke.gradient->xform[2] /= sy;
                s->stroke.gradient->xform[3] /= sy;
            }
        }
        for (NSVGpath *p = s->paths; p != NULL; p = p->next) {
            p->bounds[0] *= sx;
            p->bounds[1] *= sy;
            p->bounds[2] *= sx;
            p->bounds[3] *= sy;
            for (int i = 0; i < p->npts; i++) {
                p->pts[i * 2 + 0] *= sx;
                p->pts[i * 2 + 1] *= sy;
            }
        }
    }
}

/*
 * Rasterize an SVG document to out_rgba (w * h * 4 bytes, straight-alpha RGBA8).
 * When has_tint != 0, every non-none fill and stroke is overridden with
 * (tint_r, tint_g, tint_b, tint_a) for monochrome icons. Returns 1 on success.
 */
int dagda_svg_rasterize(
    const uint8_t *data,
    size_t len,
    int w,
    int h,
    int has_tint,
    uint8_t tint_r,
    uint8_t tint_g,
    uint8_t tint_b,
    uint8_t tint_a,
    uint8_t *out_rgba
) {
    if (!out_rgba || w <= 0 || h <= 0 || w > DAGDA_IMGDEC_MAX_DIM || h > DAGDA_IMGDEC_MAX_DIM) {
        return 0;
    }
    NSVGimage *img = dagda_svg_parse_copy(data, len);
    if (!img) {
        return 0;
    }
    if (has_tint) {
        dagda_svg_apply_tint(img, tint_r, tint_g, tint_b, tint_a);
    }
    NSVGrasterizer *rast = nsvgCreateRasterizer();
    if (!rast) {
        nsvgDelete(img);
        return 0;
    }
    float sx = (float)w / img->width;
    float sy = (float)h / img->height;
    float scale = sx;
    if (fabsf(sx - sy) > 1e-4f) {
        dagda_svg_scale_nonuniform(img, sx, sy);
        scale = 1.0f;
    }
    memset(out_rgba, 0, (size_t)w * (size_t)h * 4);
    nsvgRasterize(rast, img, 0.0f, 0.0f, scale, out_rgba, w, h, w * 4);
    nsvgDeleteRasterizer(rast);
    nsvgDelete(img);
    return 1;
}
