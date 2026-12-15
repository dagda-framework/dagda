/*
 * dagda_imgdec.c: narrow C ABI over Dagda's vendored single-file image
 * decoders (#344):
 *   - simplewebp.h  (WebP VP8, VP8L, VP8X+ALPH)
 *   - stb_image.h   (GIF still and animated, compiled with STBI_ONLY_GIF)
 *   - nanosvg.h + nanosvgrast.h (SVG parse and CPU rasterization)
 *
 * Every function is stateless and safe to call concurrently from async decode
 * worker threads. Buffers returned to Odin must be freed with dagda_imgdec_free;
 * parsed SVG handles must be freed with dagda_svg_free.
 */

#include <limits.h>
#include <math.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

/* Hard dimension and default pixel/animation caps. */
#define DAGDA_IMGDEC_MAX_DIM 16384
#define DAGDA_IMGDEC_HARD_MAX_PIXELS ((size_t)DAGDA_IMGDEC_MAX_DIM * (size_t)DAGDA_IMGDEC_MAX_DIM)
#define DAGDA_IMGDEC_DEFAULT_MAX_PIXELS ((size_t)64 * 1024 * 1024)
#define DAGDA_IMGDEC_DEFAULT_MAX_ANIM_BYTES ((size_t)256 * 1024 * 1024)
#define DAGDA_IMGDEC_MAX_ANIM_FRAMES 4096

#define SIMPLEWEBP_DISABLE_STDIO
#define SIMPLEWEBP_IMPLEMENTATION
#include "simplewebp.h"

#define STBI_NO_STDIO
#define STBI_NO_FAILURE_STRINGS
#define STBI_ONLY_GIF
#define STBI_MAX_DIMENSIONS DAGDA_IMGDEC_MAX_DIM
#define STB_IMAGE_STATIC
#define STB_IMAGE_IMPLEMENTATION
#include "stb_image.h"

#define NANOSVG_IMPLEMENTATION
#include "nanosvg.h"

#define NANOSVGRAST_IMPLEMENTATION
#include "nanosvgrast.h"

static size_t dagda_effective_max_pixels(size_t max_pixels) {
    if (max_pixels == 0) {
        return DAGDA_IMGDEC_DEFAULT_MAX_PIXELS;
    }
    if (max_pixels > DAGDA_IMGDEC_HARD_MAX_PIXELS) {
        return DAGDA_IMGDEC_HARD_MAX_PIXELS;
    }
    return max_pixels;
}

void dagda_imgdec_free(void *ptr) {
    free(ptr);
}

/*
 * Decode a single still WebP image (VP8, VP8L, or VP8X+ALPH) to straight-alpha
 * RGBA8. Checks header dimensions against DAGDA_IMGDEC_MAX_DIM and max_pixels
 * (0 = default 64 MP) BEFORE allocating pixel buffers. Returns heap-allocated
 * buffer of (*out_w) * (*out_h) * 4 bytes, or NULL on failure.
 */
uint8_t *dagda_webp_decode(
    const uint8_t *data,
    size_t len,
    size_t max_pixels,
    int *out_w,
    int *out_h
) {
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
    size_t pix_cap = dagda_effective_max_pixels(max_pixels);
    if (w == 0 || h == 0 || w > DAGDA_IMGDEC_MAX_DIM || h > DAGDA_IMGDEC_MAX_DIM || w > pix_cap / h) {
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
 * Pre-scan a GIF logical screen header and every image descriptor BEFORE calling
 * stb_image, rejecting oversized dimensions, frame counts > max_frames, or total
 * decoded byte budgets > byte_cap without allocating pixel buffers.
 */
static int dagda_gif_prescan(
    const uint8_t *data,
    size_t len,
    size_t pix_cap,
    size_t byte_cap,
    int max_frames
) {
    if (len < 13) {
        return 0;
    }
    if (!(data[0] == 'G' && data[1] == 'I' && data[2] == 'F' && data[3] == '8' &&
          (data[4] == '7' || data[4] == '9') && data[5] == 'a')) {
        return 0;
    }
    size_t sw = (size_t)data[6] | ((size_t)data[7] << 8);
    size_t sh = (size_t)data[8] | ((size_t)data[9] << 8);
    if (sw == 0 || sh == 0 || sw > DAGDA_IMGDEC_MAX_DIM || sh > DAGDA_IMGDEC_MAX_DIM || sw > pix_cap / sh) {
        return 0;
    }
    size_t frame_bytes = sw * sh * 4;
    if (frame_bytes == 0) {
        return 0;
    }

    size_t pos = 13;
    uint8_t gflags = data[10];
    if (gflags & 0x80u) {
        size_t gct_bytes = (size_t)3u * ((size_t)1u << ((gflags & 7u) + 1u));
        if (gct_bytes > len - pos) {
            return 0;
        }
        pos += gct_bytes;
    }

    int frames = 0;
    while (pos < len) {
        uint8_t tag = data[pos++];
        if (tag == 0x3Bu) {
            break;
        } else if (tag == 0x21u) {
            if (pos >= len) {
                return 0;
            }
            uint8_t ext = data[pos++];
            if (ext == 0xF9u) {
                if (pos >= len) {
                    return 0;
                }
                uint8_t gce_len = data[pos++];
                if (gce_len > len - pos) {
                    return 0;
                }
                pos += gce_len;
                if (gce_len != 4u) {
                    continue;
                }
            }
            /* Skip extension sub-blocks until 0-byte terminator. */
            for (;;) {
                if (pos >= len) {
                    return 0;
                }
                uint8_t sub = data[pos++];
                if (sub == 0u) {
                    break;
                }
                if (sub > len - pos) {
                    return 0;
                }
                pos += sub;
            }
        } else if (tag == 0x2Cu) {
            if (len - pos < 9u) {
                return 0;
            }
            size_t ix = (size_t)data[pos + 0] | ((size_t)data[pos + 1] << 8);
            size_t iy = (size_t)data[pos + 2] | ((size_t)data[pos + 3] << 8);
            size_t iw = (size_t)data[pos + 4] | ((size_t)data[pos + 5] << 8);
            size_t ih = (size_t)data[pos + 6] | ((size_t)data[pos + 7] << 8);
            uint8_t lflags = data[pos + 8];
            pos += 9u;

            if (ix + iw > sw || iy + ih > sh) {
                return 0;
            }
            if (lflags & 0x80u) {
                size_t lct_bytes = (size_t)3u * ((size_t)1u << ((lflags & 7u) + 1u));
                if (lct_bytes > len - pos) {
                    return 0;
                }
                pos += lct_bytes;
            } else if (!(gflags & 0x80u)) {
                return 0;
            }

            frames++;
            if (frames > max_frames) {
                return 0;
            }
            /* For multi-frame GIFs, account for frames + stb's working canvas buffer. */
            size_t needed_slots = (frames > 1) ? (size_t)(frames + 1) : (size_t)1;
            if (byte_cap > 0 && needed_slots > byte_cap / frame_bytes) {
                return 0;
            }

            /* LZW minimum code size + sub-blocks. */
            if (pos >= len) {
                return 0;
            }
            pos++;
            for (;;) {
                if (pos >= len) {
                    return 0;
                }
                uint8_t sub = data[pos++];
                if (sub == 0u) {
                    break;
                }
                if (sub > len - pos) {
                    return 0;
                }
                pos += sub;
            }
        } else {
            return 0;
        }
    }
    return frames > 0 ? 1 : 0;
}

/*
 * Decode a still or animated GIF to tightly packed RGBA8 frames
 * ((*out_w) * (*out_h) * 4 * (*out_frames) bytes) and an array of *out_frames
 * int delays in milliseconds. Pre-scans headers against max_pixels and
 * max_total_bytes BEFORE invoking stb_image. Both returned buffers must be
 * freed with dagda_imgdec_free. Returns NULL on failure.
 */
uint8_t *dagda_gif_decode(
    const uint8_t *data,
    size_t len,
    size_t max_pixels,
    size_t max_total_bytes,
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

    size_t pix_cap = dagda_effective_max_pixels(max_pixels);
    size_t byte_cap = (max_total_bytes == 0) ? DAGDA_IMGDEC_DEFAULT_MAX_ANIM_BYTES : max_total_bytes;
    if (!dagda_gif_prescan(data, len, pix_cap, byte_cap, DAGDA_IMGDEC_MAX_ANIM_FRAMES)) {
        return NULL;
    }

    int w = 0, h = 0, frames = 0, comp = 0;
    int *delays = NULL;
    stbi_uc *rgba = stbi_load_gif_from_memory(data, (int)len, &delays, &w, &h, &frames, &comp, 4);
    if (!rgba) {
        free(delays);
        return NULL;
    }
    if (w <= 0 || h <= 0 || frames <= 0 || frames > DAGDA_IMGDEC_MAX_ANIM_FRAMES ||
        w > DAGDA_IMGDEC_MAX_DIM || h > DAGDA_IMGDEC_MAX_DIM || (size_t)w > pix_cap / (size_t)h) {
        free(rgba);
        free(delays);
        return NULL;
    }
    size_t frame_bytes = (size_t)w * (size_t)h * 4;
    if (frames > 1 && (size_t)frames > byte_cap / frame_bytes) {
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

static int dagda_svg_gradient_finite(const NSVGgradient *g, size_t *bytes_acc) {
    if (!g) {
        return 1;
    }
    for (int i = 0; i < 6; i++) {
        if (!isfinite(g->xform[i])) {
            return 0;
        }
    }
    if (!isfinite(g->fx) || !isfinite(g->fy)) {
        return 0;
    }
    if (g->nstops < 0) {
        return 0;
    }
    for (int i = 0; i < g->nstops; i++) {
        if (!isfinite(g->stops[i].offset)) {
            return 0;
        }
    }
    *bytes_acc += sizeof(NSVGgradient) + (g->nstops > 1 ? (size_t)(g->nstops - 1) * sizeof(NSVGgradientStop) : 0);
    return 1;
}

/*
 * Sanitize every shape in a parsed NSVGimage: reject non-finite geometry or
 * style fields, clamp stroke width, miter limit, opacity, and dash lengths to
 * sane multiples of the image dimensions, and accumulate approximate heap bytes.
 */
static int dagda_svg_sanitize_and_measure(NSVGimage *img, size_t *out_bytes) {
    if (!img || !img->shapes) {
        return 0;
    }
    if (!isfinite(img->width) || !isfinite(img->height) || !(img->width > 0.0f) || !(img->height > 0.0f)) {
        return 0;
    }
    float max_dim = fmaxf(img->width, img->height);
    float max_stroke = fmaxf(max_dim * 4.0f, 1.0f);
    if (!isfinite(max_stroke)) {
        max_stroke = 1e6f;
    }
    float min_dash = fmaxf(max_dim * 1e-3f, 1e-3f);
    if (!isfinite(min_dash) || min_dash > max_stroke) {
        min_dash = max_stroke;
    }

    size_t bytes = sizeof(NSVGimage);
    for (NSVGshape *s = img->shapes; s != NULL; s = s->next) {
        bytes += sizeof(NSVGshape);
        if (!isfinite(s->opacity) || !isfinite(s->strokeWidth) ||
            !isfinite(s->miterLimit) || !isfinite(s->strokeDashOffset)) {
            return 0;
        }
        for (int i = 0; i < 4; i++) {
            if (!isfinite(s->bounds[i])) {
                return 0;
            }
        }
        if (s->opacity < 0.0f) s->opacity = 0.0f;
        if (s->opacity > 1.0f) s->opacity = 1.0f;

        if (s->strokeWidth < 0.0f) s->strokeWidth = 0.0f;
        if (s->strokeWidth > max_stroke) s->strokeWidth = max_stroke;

        if (s->miterLimit < 1.0f) s->miterLimit = 1.0f;
        if (s->miterLimit > 100.0f) s->miterLimit = 100.0f;

        if (s->strokeDashCount < 0) s->strokeDashCount = 0;
        if (s->strokeDashCount > 8) s->strokeDashCount = 8;
        if (s->strokeDashCount > 0) {
            float sum = 0.0f;
            for (int i = 0; i < s->strokeDashCount; i++) {
                float d = s->strokeDashArray[i];
                if (!isfinite(d) || d < 0.0f) {
                    return 0;
                }
                if (d > 0.0f && d < min_dash) {
                    d = min_dash;
                } else if (d > max_stroke) {
                    d = max_stroke;
                }
                s->strokeDashArray[i] = d;
                sum += d;
            }
            if (!(sum >= min_dash) || !isfinite(sum)) {
                s->strokeDashCount = 0;
                s->strokeDashOffset = 0.0f;
            } else {
                float period = (s->strokeDashCount & 1) ? (sum * 2.0f) : sum;
                if (isfinite(period) && period > 0.0f) {
                    s->strokeDashOffset = fmodf(s->strokeDashOffset, period);
                } else {
                    s->strokeDashOffset = 0.0f;
                }
            }
        }

        if (s->fill.type == NSVG_PAINT_LINEAR_GRADIENT || s->fill.type == NSVG_PAINT_RADIAL_GRADIENT) {
            if (!dagda_svg_gradient_finite(s->fill.gradient, &bytes)) {
                return 0;
            }
        }
        if (s->stroke.type == NSVG_PAINT_LINEAR_GRADIENT || s->stroke.type == NSVG_PAINT_RADIAL_GRADIENT) {
            if (!dagda_svg_gradient_finite(s->stroke.gradient, &bytes)) {
                return 0;
            }
        }

        for (NSVGpath *p = s->paths; p != NULL; p = p->next) {
            bytes += sizeof(NSVGpath);
            if (p->npts < 0) {
                return 0;
            }
            for (int i = 0; i < 4; i++) {
                if (!isfinite(p->bounds[i])) {
                    return 0;
                }
            }
            if (p->npts > 0 && !p->pts) {
                return 0;
            }
            size_t nfloats = (size_t)p->npts * 2u;
            bytes += nfloats * sizeof(float);
            for (size_t i = 0; i < nfloats; i++) {
                if (!isfinite(p->pts[i])) {
                    return 0;
                }
            }
        }
    }
    if (out_bytes) {
        *out_bytes = bytes;
    }
    return 1;
}

static NSVGimage *dagda_svg_parse_copy(const uint8_t *data, size_t len, size_t *out_bytes) {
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
    if (!dagda_svg_sanitize_and_measure(img, out_bytes)) {
        nsvgDelete(img);
        return NULL;
    }
    return img;
}

/*
 * Parse, validate, and sanitize an SVG document once. Returns an opaque handle
 * (NSVGimage*) to be freed with dagda_svg_free, or NULL on failure.
 */
void *dagda_svg_parse(const uint8_t *data, size_t len, float *out_w, float *out_h, size_t *out_bytes) {
    if (out_w) *out_w = 0.0f;
    if (out_h) *out_h = 0.0f;
    if (out_bytes) *out_bytes = 0;
    size_t bytes = 0;
    NSVGimage *img = dagda_svg_parse_copy(data, len, &bytes);
    if (!img) {
        return NULL;
    }
    if (out_w) *out_w = img->width;
    if (out_h) *out_h = img->height;
    if (out_bytes) *out_bytes = bytes;
    return (void *)img;
}

void dagda_svg_free(void *svg_handle) {
    if (svg_handle) {
        nsvgDelete((NSVGimage *)svg_handle);
    }
}

static NSVGgradient *dagda_svg_clone_gradient(const NSVGgradient *src) {
    if (!src) {
        return NULL;
    }
    int nstops = src->nstops > 0 ? src->nstops : 1;
    size_t sz = sizeof(NSVGgradient) + (size_t)(nstops - 1) * sizeof(NSVGgradientStop);
    NSVGgradient *dst = (NSVGgradient *)malloc(sz);
    if (!dst) {
        return NULL;
    }
    memcpy(dst, src, sz);
    return dst;
}

static NSVGimage *dagda_svg_clone(const NSVGimage *src) {
    NSVGimage *dst = (NSVGimage *)calloc(1, sizeof(NSVGimage));
    if (!dst) {
        return NULL;
    }
    dst->width = src->width;
    dst->height = src->height;
    NSVGshape **shape_tail = &dst->shapes;
    for (const NSVGshape *s = src->shapes; s != NULL; s = s->next) {
        NSVGshape *ns = (NSVGshape *)malloc(sizeof(NSVGshape));
        if (!ns) {
            nsvgDelete(dst);
            return NULL;
        }
        memcpy(ns, s, sizeof(NSVGshape));
        ns->next = NULL;
        ns->paths = NULL;
        if (s->fill.type == NSVG_PAINT_LINEAR_GRADIENT || s->fill.type == NSVG_PAINT_RADIAL_GRADIENT) {
            ns->fill.gradient = dagda_svg_clone_gradient(s->fill.gradient);
            if (s->fill.gradient && !ns->fill.gradient) {
                ns->stroke.type = NSVG_PAINT_NONE;
                ns->stroke.gradient = NULL;
                *shape_tail = ns;
                nsvgDelete(dst);
                return NULL;
            }
        }
        if (s->stroke.type == NSVG_PAINT_LINEAR_GRADIENT || s->stroke.type == NSVG_PAINT_RADIAL_GRADIENT) {
            ns->stroke.gradient = dagda_svg_clone_gradient(s->stroke.gradient);
            if (s->stroke.gradient && !ns->stroke.gradient) {
                *shape_tail = ns;
                nsvgDelete(dst);
                return NULL;
            }
        }
        *shape_tail = ns;
        shape_tail = &ns->next;

        NSVGpath **path_tail = &ns->paths;
        for (const NSVGpath *p = s->paths; p != NULL; p = p->next) {
            NSVGpath *np = (NSVGpath *)malloc(sizeof(NSVGpath));
            if (!np) {
                nsvgDelete(dst);
                return NULL;
            }
            memcpy(np, p, sizeof(NSVGpath));
            np->next = NULL;
            np->pts = NULL;
            if (p->npts > 0) {
                size_t nbytes = (size_t)p->npts * 2u * sizeof(float);
                np->pts = (float *)malloc(nbytes);
                if (!np->pts) {
                    free(np);
                    nsvgDelete(dst);
                    return NULL;
                }
                memcpy(np->pts, p->pts, nbytes);
            }
            *path_tail = np;
            path_tail = &np->next;
        }
    }
    return dst;
}

static void dagda_svg_scale_nonuniform(NSVGimage *img, float sx, float sy, float max_stroke) {
    float s_avg = sqrtf(sx * sy);
    img->width *= sx;
    img->height *= sy;
    for (NSVGshape *s = img->shapes; s != NULL; s = s->next) {
        s->bounds[0] *= sx;
        s->bounds[1] *= sy;
        s->bounds[2] *= sx;
        s->bounds[3] *= sy;
        s->strokeWidth *= s_avg;
        if (!isfinite(s->strokeWidth) || s->strokeWidth > max_stroke) {
            s->strokeWidth = max_stroke;
        }
        for (int i = 0; i < s->strokeDashCount; i++) {
            s->strokeDashArray[i] *= s_avg;
            if (!isfinite(s->strokeDashArray[i]) || s->strokeDashArray[i] > max_stroke) {
                s->strokeDashArray[i] = max_stroke;
            }
        }
        s->strokeDashOffset *= s_avg;
        if (!isfinite(s->strokeDashOffset)) {
            s->strokeDashOffset = 0.0f;
        }
        if (s->fill.type == NSVG_PAINT_LINEAR_GRADIENT || s->fill.type == NSVG_PAINT_RADIAL_GRADIENT) {
            if (s->fill.gradient) {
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

static void dagda_svg_post_tint(uint8_t *rgba, size_t npixels, uint8_t r, uint8_t g, uint8_t b, uint8_t a) {
    for (size_t i = 0; i < npixels; i++) {
        uint8_t *px = rgba + i * 4u;
        uint8_t pa = px[3];
        if (pa == 0u) {
            px[0] = 0u;
            px[1] = 0u;
            px[2] = 0u;
            continue;
        }
        px[0] = r;
        px[1] = g;
        px[2] = b;
        if (a < 255u) {
            px[3] = (uint8_t)(((unsigned int)pa * (unsigned int)a + 127u) / 255u);
        }
    }
}

/*
 * Rasterize an already-parsed SVG handle to out_rgba (w * h * 4 bytes,
 * straight-alpha RGBA8). Does not mutate svg_handle, so concurrent workers may
 * rasterize the same parsed SVG at different sizes and tints simultaneously.
 */
int dagda_svg_rasterize_parsed(
    const void *svg_handle,
    int w,
    int h,
    size_t max_pixels,
    int has_tint,
    uint8_t tint_r,
    uint8_t tint_g,
    uint8_t tint_b,
    uint8_t tint_a,
    uint8_t *out_rgba
) {
    if (!svg_handle || !out_rgba || w <= 0 || h <= 0 || w > DAGDA_IMGDEC_MAX_DIM || h > DAGDA_IMGDEC_MAX_DIM) {
        return 0;
    }
    size_t pix_cap = dagda_effective_max_pixels(max_pixels);
    if ((size_t)w > pix_cap / (size_t)h) {
        return 0;
    }
    const NSVGimage *src = (const NSVGimage *)svg_handle;
    if (!(src->width > 0.0f) || !(src->height > 0.0f) || !isfinite(src->width) || !isfinite(src->height)) {
        return 0;
    }

    float sx = (float)w / src->width;
    float sy = (float)h / src->height;
    if (!isfinite(sx) || !isfinite(sy) || !(sx > 0.0f) || !(sy > 0.0f)) {
        return 0;
    }

    NSVGrasterizer *rast = nsvgCreateRasterizer();
    if (!rast) {
        return 0;
    }

    NSVGimage *cloned = NULL;
    NSVGimage *target = (NSVGimage *)src;
    float scale = sx;
    if (fabsf(sx - sy) > 1e-4f) {
        cloned = dagda_svg_clone(src);
        if (!cloned) {
            nsvgDeleteRasterizer(rast);
            return 0;
        }
        float max_stroke = fmaxf((float)w, (float)h) * 4.0f;
        dagda_svg_scale_nonuniform(cloned, sx, sy, max_stroke);
        target = cloned;
        scale = 1.0f;
    }

    size_t npixels = (size_t)w * (size_t)h;
    memset(out_rgba, 0, npixels * 4u);
    nsvgRasterize(rast, target, 0.0f, 0.0f, scale, out_rgba, w, h, w * 4);
    nsvgDeleteRasterizer(rast);
    if (cloned) {
        nsvgDelete(cloned);
    }
    if (has_tint) {
        dagda_svg_post_tint(out_rgba, npixels, tint_r, tint_g, tint_b, tint_a);
    }
    return 1;
}

/* Convenience one-shot helpers (used by fuzz harnesses and simple tests). */
int dagda_svg_measure(const uint8_t *data, size_t len, float *out_w, float *out_h) {
    if (!out_w || !out_h) {
        return 0;
    }
    void *h = dagda_svg_parse(data, len, out_w, out_h, NULL);
    if (!h) {
        return 0;
    }
    dagda_svg_free(h);
    return 1;
}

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
    void *handle = dagda_svg_parse(data, len, NULL, NULL, NULL);
    if (!handle) {
        return 0;
    }
    int ok = dagda_svg_rasterize_parsed(handle, w, h, 0, has_tint, tint_r, tint_g, tint_b, tint_a, out_rgba);
    dagda_svg_free(handle);
    return ok;
}
