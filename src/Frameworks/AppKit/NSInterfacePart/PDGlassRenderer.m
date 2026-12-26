// PDGlassRenderer.m - Liquid Glass drawn in software: signed distance, union, blur pyramid and the material pass
// Copyright (c) 2026 The NextDarwin Project, SPDX-License-Identifier: MPL-2.0 OR BSD-2-Clause

// liquid-glass-renderer's (MIT) shaders sdf-probe, sdf-union, blur-agx2 and background-all run on the CPU: the
// backdrop becomes linear premultiplied floats, sampled as the GPU samples a mipmapped texture clamped at its edges
#import "PDGlassRenderer.h"

#include <math.h>
#include <stdlib.h>
#include <string.h>

#if defined(__has_include) && !defined(PDGLASS_SERIAL)
#if __has_include(<dispatch/dispatch.h>)
#include <dispatch/dispatch.h>
#define PDGLASS_DISPATCH 1
#endif
#endif

#define MAX_LEVELS 16
#define MAX_SHAPES 64
#define MAX_LAYERS 8

typedef struct {
    int    w, h;
    float *rgba;
} level;

typedef struct {
    float r, gx, gy, a;
} sdf4;

typedef struct {
    float u[80];
    uint32_t words[80];
    uint8_t ext[32];
    level levels[MAX_LEVELS];
    int levelCount;
    int width, height;
    PDGlassGeometry geometry[MAX_SHAPES];
    int shapeCount;
    float smoothness;
} pass;

static float clampf(float v, float lo, float hi) { return v < lo ? lo : v > hi ? hi : v; }
static float sat(float v) { return clampf(v, 0.0f, 1.0f); }
static float mixf(float a, float b, float t) { return a + (b - a) * t; }

static float U(const pass *p, int offset) { return p->u[offset / 4]; }

static float E(const pass *p, int offset)
{
    float f;
    memcpy(&f, p->ext + offset, 4);
    return f;
}

static bool flag(const pass *p, int offset) { return p->ext[offset] != 0; }

static void H4(const pass *p, int offset, float out[4])
{
    uint32_t a = p->words[offset / 4], b = p->words[offset / 4 + 1];

    out[0] = PDGlassHalfFloat((uint16_t)(a & 0xffff));
    out[1] = PDGlassHalfFloat((uint16_t)(a >> 16));
    out[2] = PDGlassHalfFloat((uint16_t)(b & 0xffff));
    out[3] = PDGlassHalfFloat((uint16_t)(b >> 16));
}

static float h(float x)
{
    uint16_t bits;

    return PDGlassHalfBits(x, &bits) ? PDGlassHalfFloat(bits) : x;
}

static float hc(uint16_t bits) { return PDGlassHalfFloat(bits); }

static float srgbToLinear[256];
static uint8_t linearToSrgb[8192];

static void buildTables(void)
{
    static bool built;

    if (built)
        return;
    for (int i = 0; i < 256; i++) {
        float c = i / 255.0f;
        srgbToLinear[i] = c <= 0.04045f ? c / 12.92f : powf((c + 0.055f) / 1.055f, 2.4f);
    }
    for (int i = 0; i < 8192; i++) {
        float c = i / 8191.0f;
        float s = c <= 0.0031308f ? c * 12.92f : 1.055f * powf(c, 1.0f / 2.4f) - 0.055f;
        linearToSrgb[i] = (uint8_t)lrintf(clampf(s, 0, 1) * 255.0f);
    }
    built = true;
}

static uint8_t encode(float linear)
{
    return linearToSrgb[(int)(clampf(linear, 0, 1) * 8191.0f + 0.5f)];
}

static uint32_t *row(const PDGlassBitmap *b, int y)
{
    return (uint32_t *)((uint8_t *)b->pixels + (size_t)y * b->bytesPerRow);
}

static void unpackPixel(uint32_t word, float out[4])
{
    unsigned a = word >> 24;

    if (a == 0) {
        out[0] = out[1] = out[2] = out[3] = 0;
        return;
    }
    float alpha = a / 255.0f;
    unsigned c[3] = { (word >> 16) & 255, (word >> 8) & 255, word & 255 };

    for (int i = 0; i < 3; i++) {
        unsigned straight = a == 255 ? c[i] : (c[i] * 255 + a / 2) / a;
        out[i] = srgbToLinear[straight > 255 ? 255 : straight] * alpha;
    }
    out[3] = alpha;
}

static uint32_t packPixel(const float in[4])
{
    float alpha = sat(in[3]);
    unsigned a = (unsigned)lrintf(alpha * 255.0f);

    if (a == 0)
        return 0;
    unsigned c[3];
    for (int i = 0; i < 3; i++) {
        unsigned s = encode(in[i] / alpha);
        c[i] = (s * a + 127) / 255;
    }
    return (a << 24) | (c[0] << 16) | (c[1] << 8) | c[2];
}

static void bilinear(const level *lv, float u, float v, float out[4])
{
    float x = u * lv->w - 0.5f, y = v * lv->h - 0.5f;
    float fx0 = floorf(x), fy0 = floorf(y);
    float fx = x - fx0, fy = y - fy0;
    int x0 = (int)fx0, y0 = (int)fy0, x1 = x0 + 1, y1 = y0 + 1;

    x0 = x0 < 0 ? 0 : x0 >= lv->w ? lv->w - 1 : x0;
    x1 = x1 < 0 ? 0 : x1 >= lv->w ? lv->w - 1 : x1;
    y0 = y0 < 0 ? 0 : y0 >= lv->h ? lv->h - 1 : y0;
    y1 = y1 < 0 ? 0 : y1 >= lv->h ? lv->h - 1 : y1;
    const float *a = lv->rgba + ((size_t)y0 * lv->w + x0) * 4, *b = lv->rgba + ((size_t)y0 * lv->w + x1) * 4;
    const float *c = lv->rgba + ((size_t)y1 * lv->w + x0) * 4, *d = lv->rgba + ((size_t)y1 * lv->w + x1) * 4;
    for (int i = 0; i < 4; i++) {
        float top = a[i] + (b[i] - a[i]) * fx, bottom = c[i] + (d[i] - c[i]) * fx;
        out[i] = top + (bottom - top) * fy;
    }
}

static void textureLod(const pass *p, float u, float v, float lod, float out[4])
{
    float maxLevel = (float)(p->levelCount - 1);

    if (!(lod > 0))
        lod = 0;
    if (lod > maxLevel)
        lod = maxLevel;
    int l0 = (int)floorf(lod);
    float f = lod - (float)l0;

    bilinear(&p->levels[l0], u, v, out);
    if (f > 0 && l0 + 1 < p->levelCount) {
        float next[4];

        bilinear(&p->levels[l0 + 1], u, v, next);
        for (int i = 0; i < 4; i++)
            out[i] += (next[i] - out[i]) * f;
    }
}

// rows are shaded in bands of this many, spread over the cores where there is libdispatch
#define BAND 8

static void parallel(size_t count, void *context, void (*work)(void *, size_t))
{
#if PDGLASS_DISPATCH
    if (count > 1) {
        dispatch_apply_f(count, dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), context, work);
        return;
    }
#endif
    for (size_t i = 0; i < count; i++)
        work(context, i);
}

static const float blurTaps[13][3] = {
    { 1, -1, 0.07708740234375f }, { -1, -1, 0.07708740234375f }, { -1, 1, 0.07708740234375f },
    { 1, 1, 0.07708740234375f },  { 0, 0, 0.10546875f },         { -1, 0, 0.0902099609375f },
    { 0, -1, 0.0902099609375f },  { 1, 0, 0.0902099609375f },    { 0, 1, 0.0902099609375f },
    { -2, 0, 0.05633544921875f }, { 0, -2, 0.05633544921875f },  { 2, 0, 0.05633544921875f },
    { 0, 2, 0.05633544921875f },
};

typedef struct {
    const PDGlassBitmap *bitmap;
    const level *src;
    level *dst;
    // a source exactly twice the destination puts every tap between four texels: their means, padded by BOX_PAD
    float *box;
    int boxWidth;
} levelJob;

#define BOX_PAD 4

static void unpackRows(void *context, size_t band)
{
    levelJob *job = context;

    for (int y = (int)band * BAND; y < job->dst->h && y < ((int)band + 1) * BAND; y++) {
        const uint32_t *src = row(job->bitmap, y);
        float *dst = job->dst->rgba + (size_t)y * job->dst->w * 4;

        for (int x = 0; x < job->dst->w; x++)
            unpackPixel(src[x], dst + x * 4);
    }
}

static void boxRows(void *context, size_t band)
{
    levelJob *job = context;
    const level *s = job->src;
    int rows = s->h + 2 * BOX_PAD - 1;

    for (int j = (int)band * BAND; j < rows && j < ((int)band + 1) * BAND; j++) {
        int y0 = j - BOX_PAD, y1 = y0 + 1;

        y0 = y0 < 0 ? 0 : y0 >= s->h ? s->h - 1 : y0;
        y1 = y1 < 0 ? 0 : y1 >= s->h ? s->h - 1 : y1;
        for (int i = 0; i < job->boxWidth; i++) {
            int x0 = i - BOX_PAD, x1 = x0 + 1;

            x0 = x0 < 0 ? 0 : x0 >= s->w ? s->w - 1 : x0;
            x1 = x1 < 0 ? 0 : x1 >= s->w ? s->w - 1 : x1;
            const float *a = s->rgba + ((size_t)y0 * s->w + x0) * 4, *b = s->rgba + ((size_t)y0 * s->w + x1) * 4;
            const float *c = s->rgba + ((size_t)y1 * s->w + x0) * 4, *d = s->rgba + ((size_t)y1 * s->w + x1) * 4;
            float *out = job->box + ((size_t)j * job->boxWidth + i) * 4;

            for (int k = 0; k < 4; k++)
                out[k] = ((a[k] + b[k]) * 0.5f + (c[k] + d[k]) * 0.5f) * 0.5f;
        }
    }
}

static void downsampleRows(void *context, size_t band)
{
    levelJob *job = context;
    level *dst = job->dst;
    float px = 1.0f / dst->w, py = 1.0f / dst->h, s[4];

    for (int y = (int)band * BAND; y < dst->h && y < ((int)band + 1) * BAND; y++) {
        for (int x = 0; x < dst->w; x++) {
            float sum[4] = { 0, 0, 0, 0 };
            float *out = dst->rgba + ((size_t)y * dst->w + x) * 4;

            for (int t = 0; t < 13; t++) {
                if (job->box != NULL) {
                    int i = 2 * x + 2 * (int)blurTaps[t][0] + BOX_PAD, j = 2 * y + 2 * (int)blurTaps[t][1] + BOX_PAD;

                    memcpy(s, job->box + ((size_t)j * job->boxWidth + i) * 4, sizeof s);
                } else {
                    bilinear(job->src, (x + 0.5f + blurTaps[t][0]) * px, (y + 0.5f + blurTaps[t][1]) * py, s);
                }
                for (int k = 0; k < 4; k++)
                    sum[k] += s[k] * blurTaps[t][2];
            }
            memcpy(out, sum, sizeof sum);
        }
    }
}

static bool buildPyramid(pass *p, const PDGlassBitmap *bitmap, int levels)
{
    level *base = &p->levels[0];
    levelJob job = { bitmap, NULL, base, NULL, 0 };

    base->w = bitmap->width;
    base->h = bitmap->height;
    base->rgba = malloc((size_t)base->w * base->h * 4 * sizeof(float));
    if (base->rgba == NULL)
        return false;
    parallel(((size_t)base->h + BAND - 1) / BAND, &job, unpackRows);
    p->levelCount = 1;
    if (levels > MAX_LEVELS)
        levels = MAX_LEVELS;
    for (int l = 1; l < levels; l++) {
        const level *src = &p->levels[l - 1];
        level *dst = &p->levels[l];

        dst->w = src->w / 2 > 1 ? src->w / 2 : 1;
        dst->h = src->h / 2 > 1 ? src->h / 2 : 1;
        dst->rgba = malloc((size_t)dst->w * dst->h * 4 * sizeof(float));
        if (dst->rgba == NULL)
            return false;
        p->levelCount = l + 1;
        job = (levelJob){ bitmap, src, dst, NULL, 0 };
        if (src->w == 2 * dst->w && src->h == 2 * dst->h) {
            int rows = src->h + 2 * BOX_PAD - 1;

            job.boxWidth = src->w + 2 * BOX_PAD - 1;
            job.box = malloc((size_t)job.boxWidth * rows * 4 * sizeof(float));
            if (job.box != NULL)
                parallel(((size_t)rows + BAND - 1) / BAND, &job, boxRows);
        }
        parallel(((size_t)dst->h + BAND - 1) / BAND, &job, downsampleRows);
        free(job.box);
        if (dst->w == 1 && dst->h == 1)
            break;
    }
    return true;
}

static void freePyramid(pass *p)
{
    for (int l = 0; l < p->levelCount; l++)
        free(p->levels[l].rgba);
    p->levelCount = 0;
}

static float sdfHalf(float x) { return h(x); }

static void supercircle(float px, float py, float ex, float ey, float radius, float bx, float by, float out[3])
{
    float r = fabsf(radius), scaled = r * 1.5286649465560913f;
    float reach = mixf(scaled, r, fmaxf(bx, by));
    float qx = px - ex + reach, qy = py - ey + reach;
    float zx = fabsf(fmaxf(0, (px - ex + scaled) / scaled)), zy = fabsf(fmaxf(0, (py - ey + scaled) / scaled));
    float len = sqrtf(zx * zx + zy * zy), hi = fmaxf(zx, zy), lo = fminf(zx, zy);
    float t = hi == 0 ? 0 : clampf(lo / hi, 0, 1);
    float poly = ((((3.1560099124908447f - t * 0.9260540008544922f) * t - 3.6412200927734375f) * t + 1.268030047416687f) * t +
                  0.2685309946537018f);
    float curve = len + 1.0f - 1.0f / (1.0f - t * t * clampf(len, 0, 1) * poly);
    float rx = fmaxf(0, zx * 1.5286649465560913f - 0.5286650061607361f), ry = fmaxf(0, zy * 1.5286649465560913f - 0.5286650061607361f);
    float circle = sqrtf(rx * rx + ry * ry) * 0.6541655659675598f + 0.3458344340324402f;
    float direction = zy > zx ? 1.0f : -1.0f;
    float w = clampf(0.5f - direction + direction * t, 0, 1);
    float d = scaled * sdfHalf(mixf(mixf(curve, circle, bx), mixf(curve, circle, by), w) - 1.0f);
    float ppx = fmaxf(0, qx), ppy = fmaxf(0, qy), dot = ppx * ppx + ppy * ppy;

    out[0] = fminf(fmaxf(qx, qy), 0) + d;
    if (dot > 0) {
        float inv = 1.0f / sqrtf(dot);

        out[1] = ppx * inv;
        out[2] = ppy * inv;
    } else {
        out[1] = qx > qy ? 1 : 0;
        out[2] = qx > qy ? 0 : 1;
    }
}

static sdf4 computeSdf(const PDGlassGeometry *g, float u, float v)
{
    const float *a = g->values[0], *m = g->values[1], *b = g->values[2];
    float px = g->transform[0][0] * u + g->transform[0][1] * v + g->transform[0][2];
    float py = g->transform[1][0] * u + g->transform[1][1] * v + g->transform[1][2];
    float sx = px >= 0 ? 1 : -1, sy = py >= 0 ? 1 : -1;
    int mode = (int)fabsf(a[2]);
    float result[3];

    if (mode < 4) {
        float qx = fabsf(px) - a[0], qy = fabsf(py) - a[1];

        result[0] = fmaxf(qx, qy);
        result[1] = (qx > qy ? 1 : 0) * sx;
        result[2] = (qx > qy ? 0 : 1) * sy;
    } else if (mode == 4) {
        supercircle(fabsf(px), fabsf(py), a[0], a[1], b[2], b[0], b[1], result);
        result[1] *= sx;
        result[2] *= sy;
    } else {
        float avg[4] = { (b[0] + b[1]) * 0.5f, (b[0] + b[3]) * 0.5f, (b[3] + b[2]) * 0.5f, (b[1] + b[2]) * 0.5f };
        float extent[4] = { a[0], a[1], a[0], a[1] }, weight[4], next[3];

        for (int i = 0; i < 4; i++) {
            float wv = clampf((-1.5286649465560913f - extent[i] / avg[i]) * -1.891557216644287f, 0, 1);
            weight[i] = avg[i] < 0 ? wv : 1;
        }
        supercircle(px, py, a[0], a[1], b[1], weight[0], weight[3], result);
        supercircle(-px, py, a[0], a[1], b[0], weight[0], weight[1], next);
        next[1] = -next[1];
        if (next[0] > result[0])
            memcpy(result, next, sizeof next);
        supercircle(px, -py, a[0], a[1], b[2], weight[2], weight[3], next);
        next[2] = -next[2];
        if (next[0] > result[0])
            memcpy(result, next, sizeof next);
        supercircle(-px, -py, a[0], a[1], b[3], weight[2], weight[1], next);
        next[1] = -next[1];
        next[2] = -next[2];
        if (next[0] > result[0])
            memcpy(result, next, sizeof next);
    }
    float nx = result[1], ny = result[2];
    if (a[3] != 0) {
        float rx = px, ry = a[0] * py / a[1], l = sqrtf(rx * rx + ry * ry);

        if (l > 0) {
            rx /= l;
            ry /= l;
        }
        nx = mixf(nx, rx, a[3]);
        ny = mixf(ny, ry, a[3]);
    }
    float l = sqrtf(nx * nx + ny * ny);
    if (l > 0) {
        nx /= l;
        ny /= l;
    }
    return (sdf4){ result[0], nx * m[0] + ny * m[1], nx * m[2] + ny * m[3], 1 };
}

static sdf4 sdfUnion(sdf4 a, sdf4 b, float smoothness)
{
    if (b.a == 0) {
        b.r = 10000;
        b.gx = b.gy = 0;
    }
    float k = clampf(0.5f - 0.5f * (a.gx * b.gx + a.gy * b.gy), 0, 1) * smoothness;

    if (k == 0 && a.r == b.r)
        return (sdf4){ a.r, a.gx, a.gy, 1 };
    float hv = clampf(0.5f + 0.5f * (b.r - a.r) / k, 0, 1);
    return (sdf4){ mixf(b.r, a.r, hv) - k * hv * (1 - hv), mixf(b.gx, a.gx, hv), mixf(b.gy, a.gy, hv), 1 };
}

static sdf4 sdfAt(const pass *p, float u, float v)
{
    sdf4 acc = computeSdf(&p->geometry[0], u, v);

    for (int i = 1; i < p->shapeCount; i++)
        acc = sdfUnion(acc, computeSdf(&p->geometry[i], u, v), p->smoothness);
    return acc;
}

static float shadowProfile(float d)
{
    float x = h(sat(h(h(h(d) * 0.25f) + 0.5f)));

    x = h(h(x * 4.0f) - 2.0f);
    float x2 = h(x * x);
    float q = h(fmaf(hc(0x1A0D), x2, hc(0xA869)));
    q = h(fmaf(q, x2, hc(0x3162)));
    q = h(fmaf(q, x2, hc(0xB87C)));
    return h(fmaf(q, x, 0.5f));
}

static float displacement(float distance, float amount, float invHeight)
{
    float t = sat(-distance * invHeight);

    return amount - amount * sat(sqrtf((2.0f - t) * t));
}

static float lodForRadius(float radius)
{
    return fmaxf(0, log2f(radius < 2.0f ? radius * 0.5f + 1.0f : radius));
}

static float lodForDistance(const pass *p, float distance)
{
    float a[3] = { U(p, 176), U(p, 180), U(p, 184) }, b[3] = { U(p, 180), U(p, 184), U(p, 188) };
    float t[3];

    for (int i = 0; i < 3; i++) {
        float range = b[i] - a[i];

        t[i] = range == 0 ? 0 : clampf(fmaf(distance, 1.0f / range, -a[i] / range), 0, 1);
    }
    float radius = (U(p, 160) - (U(p, 164) * t[0] + U(p, 168) * t[1] + U(p, 172) * t[2])) * U(p, 40);
    return lodForRadius(radius);
}

static void zeroTiny(float c[3])
{
    for (int i = 0; i < 3; i++)
        if (fabsf(c[i]) < 0.000001f)
            c[i] = 0;
}

static void cleanSample(const pass *p, float u, float v, float lod, float out[4])
{
    textureLod(p, u, v, lod, out);
    zeroTiny(out);
}

static void straight(const float c[4], float out[3])
{
    float a = fmaxf(c[3], 0.000001f);

    for (int i = 0; i < 3; i++)
        out[i] = c[i] / a;
    zeroTiny(out);
}

static void unpremultipliedSample(const pass *p, float u, float v, float radius, float out[3])
{
    float c[4];

    textureLod(p, u, v, lodForRadius(radius), c);
    straight(c, out);
}

static void fourTap(const pass *p, float u, float v, float lod, float out[4])
{
    float ox = lod * 0.25f / p->width, oy = lod * 0.25f / p->height, s[4];
    const float d[4][2] = { { ox, oy }, { ox, -oy }, { -ox, oy }, { -ox, -oy } };

    out[0] = out[1] = out[2] = out[3] = 0;
    for (int k = 0; k < 4; k++) {
        textureLod(p, u + d[k][0], v + d[k][1], lod, s);
        for (int i = 0; i < 4; i++)
            out[i] += s[i] * 0.25f;
    }
    zeroTiny(out);
}

static void aberrate(const pass *p, float u, float v, float ox, float oy, float lod, float out[4])
{
    float sum[4] = { 0, 0, 0, 0 }, t = 1, c[4];

    for (int i = 0; i < 3; i++) {
        fourTap(p, u + t * ox, v + t * oy, lod, c);
        float a = fmaxf(c[3], 0.000001f);
        sum[0] += c[0] / a * t;
        sum[1] += c[1] / a * (1 - t);
        sum[3] += c[3];
        t -= 0.3333333432674408f;
    }
    t = 0;
    for (int i = 0; i < 4; i++) {
        fourTap(p, u - t * ox, v - t * oy, lod, c);
        float a = fmaxf(c[3], 0.000001f);
        sum[1] += c[1] / a * (1 - t);
        sum[2] += c[2] / a * t;
        sum[3] += c[3];
        t += 0.3333333432674408f;
    }
    float alpha = sum[3] * 0.1428571492433548f;
    float r = sum[0] * 0.5f, g = sum[1] * 0.3333333432674408f, b = sum[2] * 0.5f;
    out[0] = r * alpha;
    out[1] = g * alpha;
    out[2] = b;
    out[3] = alpha * alpha;
}

static void applyMatrix(const pass *p, int offset, const float in[3], float out[3])
{
    float r[4], g[4], b[4];

    H4(p, offset, r);
    H4(p, offset + 8, g);
    H4(p, offset + 16, b);
    out[0] = in[0] * r[0] + in[1] * r[1] + in[2] * r[2] + r[3];
    out[1] = in[0] * g[0] + in[1] * g[1] + in[2] * g[2] + g[3];
    out[2] = in[0] * b[0] + in[1] * b[1] + in[2] * b[2] + b[3];
}

static void saturationClip(const pass *p, const float in[3], float out[3])
{
    float luma = in[0] * 0.2125999927520752f + in[1] * 0.7152000069618225f + in[2] * 0.0722000002861023f;
    float c = sat(1.0f - luma * E(p, 16)), w = 1.0f + (1.0f - c) * 0.30000001192092896f;

    for (int i = 0; i < 3; i++)
        out[i] = mixf(c * luma, c * in[i], w);
}

static void mappedFace(const pass *p, const float in[3], float out[3])
{
    float rgb[3] = { in[0], in[1], in[2] };

    if (E(p, 16) > 0)
        saturationClip(p, in, rgb);
    applyMatrix(p, 80, rgb, out);
}

static float highlight(const pass *p, sdf4 s, float width, float coverage)
{
    float height = U(p, 272), d = s.r + U(p, 284);
    bool stroke = flag(p, 22);

    if (height <= 0 || d >= width * 0.5f || (stroke ? coverage >= 1 : height + width * 0.5f <= -d) || s.a == 0)
        return 0;
    float profile = 1;
    if (!stroke) {
        float ramp = 1.0f - sat(-d / height);
        profile = mixf(ramp != 0 ? 1.0f : 0.0f, ramp, 0.75f);
    }
    float inner = stroke ? 1.0f - coverage : sat((d + height) / width + 0.5f);
    float mask = profile * s.a * inner * sat(-d / width + 0.5f);
    float angle = U(p, 264) * s.gx + U(p, 268) * s.gy;
    float spread = U(p, 276), denom = fmaxf(1.0f - spread, 0.000001f);
    float lobes[2] = { clampf((angle - spread) / denom, 0, 1) * mask, clampf((-angle - spread) / denom, 0, 1) * mask };

    for (int i = 0; i < 2; i++)
        lobes[i] /= fmaxf(1.0f + U(p, 280) * (1.0f - lobes[i]), 0.000001f);
    return lobes[0] + lobes[1];
}

static float ringShadow(const pass *p, float u, float v, float coverage)
{
    if (U(p, 256) <= 0 || (coverage <= 0 && U(p, 260) >= 1))
        return 0;
    sdf4 shifted = sdfAt(p, u + U(p, 240), v + U(p, 244));
    float invRadius = 1.0f / fmaxf(U(p, 252), 0.000001f);
    float a = shifted.r * invRadius, b = a + U(p, 248) * invRadius;
    float ring = h(sat(h(shadowProfile(a * 0.707099974155426f) - shadowProfile(b * 0.707099974155426f))));
    return U(p, 256) * shifted.a * ring * mixf(1.0f, coverage, U(p, 260));
}

// background-all's main: the glass colour at a pixel, premultiplied, NO where nothing is drawn there
static bool shade(const pass *p, float u, float v, sdf4 s, float width, float out[4])
{
    float coverage = sat(0.5f - s.r / width) * s.a;
    float gu = s.gx * U(p, 0) + s.gy * U(p, 4), gv = s.gx * U(p, 8) + s.gy * U(p, 12);
    float light = highlight(p, s, width, coverage);
    float ring = ringShadow(p, u, v, coverage);
    float shadow[4] = { 0, 0, 0, 0 };

    if (coverage < 1) {
        sdf4 shifted = sdfAt(p, u + U(p, 64), v + U(p, 68));
        float strength = U(p, 220) * shifted.a * shadowProfile(U(p, 76) * shifted.r);

        if (coverage == 0 && strength < 0.000001f && light < 0.000001f && ring < 0.000001f)
            return false;
        float r[4], g[4], b[4];
        H4(p, 128, r);
        H4(p, 136, g);
        H4(p, 144, b);
        float color[3] = { r[3], g[3], b[3] }, alpha = U(p, 156);
        if (U(p, 152) > 0.000001f) {
            float offset = displacement(s.r + U(p, 216), U(p, 56), U(p, 60)), rgb[3];

            unpremultipliedSample(p, u + offset * gu, v + offset * gv, U(p, 72), rgb);
            color[0] += U(p, 152) * (rgb[0] * r[0] + rgb[1] * r[1] + rgb[2] * r[2]);
            color[1] += U(p, 152) * (rgb[0] * g[0] + rgb[1] * g[1] + rgb[2] * g[2]);
            color[2] += U(p, 152) * (rgb[0] * b[0] + rgb[1] * b[1] + rgb[2] * b[2]);
            alpha = mixf(alpha, 1.0f, U(p, 152));
        }
        for (int i = 0; i < 3; i++)
            shadow[i] = color[i] * strength;
        shadow[3] = alpha * strength;
    }

    float face[4] = { 0, 0, 0, 0 };
    if (coverage > 0) {
        float inner = displacement(s.r, U(p, 16), U(p, 20)), sample[4], innerRGB[3];
        float su = u + inner * gu, sv = v + inner * gv, lod = lodForDistance(p, s.r + inner);

        cleanSample(p, su, sv, lod, sample);
        if (U(p, 308) != 0) {
            float dx = U(p, 312), dy = U(p, 316), a0 = U(p, 0), a1 = U(p, 4), b0 = U(p, 8), b1 = U(p, 12);
            float row0[2] = { a0 * dx + a1 * dy, dx * a1 - dy * a0 }, row1[2] = { b0 * dx + b1 * dy, dx * b1 - dy * b0 };
            float ox = row1[0] * s.gx + row1[1] * s.gy, oy = row0[0] * s.gx + row0[1] * s.gy;
            float t = sat((-s.r - E(p, 4)) * E(p, 0)), k = U(p, 308) * (1.0f - sat(sqrtf((2.0f - t) * t)));

            aberrate(p, su, sv, ox * k, oy * k, lod, sample);
        }
        float a = fmaxf(sample[3], 0.000001f);
        for (int i = 0; i < 3; i++)
            innerRGB[i] = sample[i] / a;
        if (flag(p, 21)) {
            float fillLod = lodForRadius(U(p, 292)), ox = fillLod * 0.25f / p->width, oy = fillLod * 0.25f / p->height;
            float c0[4], c1[4], avg[4], fill[3];

            textureLod(p, u + ox, v + oy, fillLod, c0);
            textureLod(p, u - ox, v - oy, fillLod, c1);
            for (int i = 0; i < 4; i++)
                avg[i] = 0.5f * (c0[i] + c1[i]);
            straight(avg, fill);
            for (int i = 0; i < 3; i++) {
                float combined = U(p, 300) * fminf(innerRGB[i], fill[i]) + U(p, 296) * fmaxf(innerRGB[i], fill[i]) +
                                 (1.0f - U(p, 300) - U(p, 296)) * innerRGB[i];
                innerRGB[i] = mixf(combined, fill[i], U(p, 304));
            }
        }
        face[0] = innerRGB[0];
        face[1] = innerRGB[1];
        face[2] = innerRGB[2];
        face[3] = 1;
        if (U(p, 224) > 0) {
            float outer = displacement(s.r, U(p, 24), U(p, 28)), outerColor[4];
            float span = U(p, 36) - U(p, 32);

            cleanSample(p, u + outer * gu, v + outer * gv, lodForDistance(p, s.r + outer), outerColor);
            float weight = sat(fmaf(s.r, 1.0f / span, -U(p, 32) / span)) * U(p, 224);
            for (int i = 0; i < 4; i++)
                face[i] = mixf(face[i], outerColor[i], weight);
        }
        if (U(p, 204) > 0) {
            float rgb[3] = { face[0], face[1], face[2] }, adjusted[3] = { face[0], face[1], face[2] }, mapped[3];

            if (E(p, 16) > 0)
                saturationClip(p, rgb, adjusted);
            applyMatrix(p, 80, adjusted, mapped);
            for (int i = 0; i < 3; i++)
                face[i] = mixf(rgb[i], mapped[i], U(p, 204));
        }
        float offset = displacement(s.r, U(p, 48), U(p, 52)), bleed[3], mappedBleed[3];
        unpremultipliedSample(p, u + offset * gu, v + offset * gv, U(p, 44), bleed);
        applyMatrix(p, 104, bleed, mappedBleed);
        float span = U(p, 196) - U(p, 192);
        float ramp = sat(fmaf(s.r, 1.0f / span, -U(p, 192) / span));
        float luma = sat(face[0] * 0.21250000596046448f + face[1] * 0.7153999805450439f + face[2] * 0.07209999859333038f);
        float darken = U(p, 208) * luma + U(p, 212);
        float weight = darken * darken * ramp;
        weight = weight * weight * U(p, 200);
        for (int i = 0; i < 3; i++)
            face[i] = mixf(face[i], mappedBleed[i], weight);
    }

    float color[4];
    for (int i = 0; i < 4; i++)
        color[i] = mixf(shadow[i], face[i], coverage);
    for (int i = 0; i < 3; i++)
        color[i] *= 1.0f - ring;
    color[3] = color[3] * (1.0f - ring) + ring;

    if (light > 0.000001f) {
        float original[3] = { 0, 0, 0 }, combined[3] = { color[0], color[1], color[2] };
        float remaining = 1.0f - color[3];

        if (color[3] < 1) {
            float base[4], adjusted[3];

            textureLod(p, u, v, 0, base);
            straight(base, original);
            memcpy(adjusted, original, sizeof adjusted);
            if (U(p, 204) > 0) {
                float mapped[3];

                mappedFace(p, original, mapped);
                if (flag(p, 24))
                    for (int i = 0; i < 3; i++)
                        mapped[i] = U(p, 288) < 0 ? fminf(mapped[i], original[i]) : fmaxf(mapped[i], original[i]);
                for (int i = 0; i < 3; i++)
                    adjusted[i] = mixf(original[i], mapped[i], U(p, 204) * light);
            }
            for (int i = 0; i < 3; i++)
                combined[i] += remaining * adjusted[i];
        }
        for (int i = 0; i < 3; i++)
            combined[i] *= 1.0f + U(p, 288) * light * (3.0f - 2.0f * combined[i]);
        float alpha = color[3] + remaining * light * (flag(p, 23) ? 1.0f : 0.0f);
        for (int i = 0; i < 3; i++)
            color[i] = combined[i] - (1.0f - alpha) * original[i];
        color[3] = alpha;
    }
    if (U(p, 228) > 0) {
        float weight = (1.0f - sat((s.r - U(p, 232)) * U(p, 236))) * U(p, 228);
        float alpha = sat(color[3]), a = fmaxf(color[3], 0.000001f);

        for (int i = 0; i < 3; i++)
            color[i] = mixf(color[i], E(p, 8) * color[i] * alpha / a, weight);
        color[3] = mixf(color[3], alpha, weight);
    }
    if (E(p, 12) > 0) {
        float a = fmaxf(color[3], 0.000001f), rgb[3] = { color[0] / a, color[1] / a, color[2] / a };

        if (p->ext[20] != 0) {
            float peak = fmaxf(rgb[0], fmaxf(rgb[1], rgb[2]));

            if (peak > E(p, 12))
                for (int i = 0; i < 3; i++)
                    rgb[i] *= E(p, 12) / peak;
        } else {
            for (int i = 0; i < 3; i++)
                rgb[i] = clampf(rgb[i], -0.75f, E(p, 12));
        }
        for (int i = 0; i < 3; i++)
            color[i] = rgb[i] * color[3];
    }
    memcpy(out, color, sizeof color);
    return true;
}

typedef struct {
    const pass *p;
    PDGlassBitmap *bitmap;
    float *distance;
    sdf4 *field;
    int rx0, ry0, rx1, ry1, sw, sh;
} shadeJob;

// the distance field over the shaded rect and a pixel round it, for the screen space derivative the shading takes
static void fieldRows(void *context, size_t band)
{
    shadeJob *job = context;
    const pass *p = job->p;

    for (int j = (int)band * BAND; j < job->sh && j < ((int)band + 1) * BAND; j++) {
        for (int i = 0; i < job->sw; i++) {
            int x = job->rx0 - 1 + i, y = job->ry0 - 1 + j;
            sdf4 s = sdfAt(p, (x + 0.5f) / p->width, (y + 0.5f) / p->height);

            job->field[(size_t)j * job->sw + i] = s;
            job->distance[(size_t)j * job->sw + i] = s.r;
        }
    }
}

static void shadeRows(void *context, size_t band)
{
    shadeJob *job = context;
    const pass *p = job->p;
    int sw = job->sw;

    for (int y = job->ry0 + (int)band * BAND; y < job->ry1 && y < job->ry0 + ((int)band + 1) * BAND; y++) {
        uint32_t *out = row(job->bitmap, y);
        int j = y - job->ry0 + 1;

        for (int x = job->rx0; x < job->rx1; x++) {
            int i = x - job->rx0 + 1;
            const float *c = job->distance + (size_t)j * sw + i;
            float dx = (x & 1) == 0 ? c[1] - c[0] : c[0] - c[-1];
            float dy = (y & 1) == 0 ? c[sw] - c[0] : c[0] - c[-sw];
            float width = fmaxf(fabsf(dx) + fabsf(dy), 0.0001f), glass[4], result[4];
            float u = (x + 0.5f) / p->width, v = (y + 0.5f) / p->height;

            if (!shade(p, u, v, job->field[(size_t)j * sw + i], width, glass))
                continue;
            const float *base = p->levels[0].rgba + ((size_t)y * p->width + x) * 4;
            for (int k = 0; k < 4; k++)
                result[k] = glass[k] + base[k] * (1.0f - sat(glass[3]));
            out[x] = packPixel(result);
        }
    }
}

static bool geometryForShapes(pass *p, const PDGlassShape *shapes, int count, double scale)
{
    double extentW = p->width / scale, extentH = p->height / scale;
    const double affine[6] = { 1, 0, 0, 1, 0, 0 };

    p->shapeCount = 0;
    for (int i = 0; i < count && p->shapeCount < MAX_SHAPES; i++) {
        const PDGlassShape *s = &shapes[i];
        double r = fmin(fmax(s->cornerRadius, 0), fmin(s->width, s->height) * 0.5);
        double origin[2] = { s->x, s->y }, size[2] = { s->width, s->height }, radii[4] = { r, r, r, r };

        if (s->width <= 0.5 || s->height <= 0.5)
            continue;
        if (PDGlassAffineRectangle(extentW, extentH, origin, size, radii, true, affine, &p->geometry[p->shapeCount]))
            p->shapeCount++;
    }
    return p->shapeCount > 0;
}

static void shapeBounds(const PDGlassShape *shapes, int count, double *x0, double *y0, double *x1, double *y1)
{
    *x0 = *y0 = INFINITY;
    *x1 = *y1 = -INFINITY;
    for (int i = 0; i < count; i++) {
        *x0 = fmin(*x0, shapes[i].x);
        *y0 = fmin(*y0, shapes[i].y);
        *x1 = fmax(*x1, shapes[i].x + shapes[i].width);
        *y1 = fmax(*y1, shapes[i].y + shapes[i].height);
    }
}

bool PDGlassMaterialForShapes(const PDGlassShape *shapes, int count, int width, int height, double scale,
                              const PDGlassStyle *style, PDGlassMaterial *out)
{
    double dimension = 0, area = -1;

    for (int i = 0; i < count; i++) {
        double a = shapes[i].width * shapes[i].height;

        if (a > area) {
            area = a;
            dimension = fmin(shapes[i].width, shapes[i].height);
        }
    }
    if (count < 1 || dimension <= 0)
        return false;
    PDGlassRecipe recipe = PDGlassRecipeDefault(style->role, style->dark, dimension);
    PDGlassLayerEffects effects = PDGlassLayerEffectsDefault();

    recipe.diffusion = clampf(style->diffusion, 0, 1);
    if (style->hasTint && style->tint[3] > 0) {
        recipe.has_tint = true;
        for (int i = 0; i < 4; i++)
            recipe.tint[i] = clampf(style->tint[i], 0, 1);
    }
    return PDGlassMaterialBuild(&recipe, width, height, (float)scale, &effects, out);
}

static float uniformAt(const PDGlassMaterial *m, int offset)
{
    float f;

    memcpy(&f, m->uniforms + offset, 4);
    return f;
}

void PDGlassExtents(const PDGlassShape *shapes, int count, double scale, const PDGlassStyle *style, double *reach, double *margin)
{
    double x0, y0, x1, y1;
    PDGlassMaterial m;

    *reach = 6;
    *margin = 16;
    if (count < 1)
        return;
    shapeBounds(shapes, count, &x0, &y0, &x1, &y1);
    int w = (int)ceil((x1 - x0) * scale) + 2, h = (int)ceil((y1 - y0) * scale) + 2;
    if (!PDGlassMaterialForShapes(shapes, count, w, h, scale, style, &m))
        return;
    float invRadius = uniformAt(&m, 76), opacity = uniformAt(&m, 220);
    if (opacity > 0 && isfinite(invRadius) && invRadius > 0)
        *reach += 2.0 / invRadius + 10.0;
    double amount = fmax(fmax(fabs(uniformAt(&m, 16)), fabs(uniformAt(&m, 24))), fmax(fabs(uniformAt(&m, 48)), fabs(uniformAt(&m, 56))));
    *margin = *reach + amount + ldexp(3.0, (int)m.blur_levels) / scale + 4;
}

double PDGlassBackdropLuminance(const PDGlassBitmap *bitmap, const PDGlassShape *shapes, int count, double scale)
{
    double sum = 0, weight = 0;

    buildTables();
    for (int i = 0; i < count; i++) {
        int x0 = (int)floor(shapes[i].x * scale), y0 = (int)floor(shapes[i].y * scale);
        int x1 = (int)ceil((shapes[i].x + shapes[i].width) * scale), y1 = (int)ceil((shapes[i].y + shapes[i].height) * scale);
        int step = (x1 - x0) * (y1 - y0) > 4096 ? 4 : 1;

        x0 = x0 < 0 ? 0 : x0;
        y0 = y0 < 0 ? 0 : y0;
        x1 = x1 > bitmap->width ? bitmap->width : x1;
        y1 = y1 > bitmap->height ? bitmap->height : y1;
        for (int y = y0; y < y1; y += step) {
            const uint32_t *r = row(bitmap, y);

            for (int x = x0; x < x1; x += step) {
                float c[4];

                unpackPixel(r[x], c);
                sum += 0.2126 * c[0] + 0.7152 * c[1] + 0.0722 * c[2] + (1 - c[3]);
                weight += 1;
            }
        }
    }
    return weight > 0 ? sum / weight : 1;
}

bool PDGlassComposite(PDGlassBitmap *bitmap, double scale, const PDGlassShape *shapes, int count, double smoothness,
                      const PDGlassMaterial *material, int clipX, int clipY, int clipWidth, int clipHeight)
{
    pass *p;
    double x0, y0, x1, y1;
    bool ok = false;

    if (bitmap->width < 1 || bitmap->height < 1 || count < 1 || !(scale > 0))
        return false;
    p = calloc(1, sizeof *p);
    if (p == NULL)
        return false;
    buildTables();
    p->width = bitmap->width;
    p->height = bitmap->height;
    p->smoothness = (float)smoothness;
    memcpy(p->u, material->uniforms, sizeof p->u);
    memcpy(p->words, material->uniforms, sizeof p->words);
    memcpy(p->ext, material->extension, sizeof material->extension);
    if (!geometryForShapes(p, shapes, count, scale))
        goto done;

    float invRadius = U(p, 76), opacity = U(p, 220);
    double reach = 6 + ((opacity > 0 && isfinite(invRadius) && invRadius > 0) ? 2.0 / invRadius + 10.0 : 0) + 4;
    shapeBounds(shapes, count, &x0, &y0, &x1, &y1);
    int rx0 = (int)floor((x0 - reach) * scale), ry0 = (int)floor((y0 - reach) * scale);
    int rx1 = (int)ceil((x1 + reach) * scale), ry1 = (int)ceil((y1 + reach) * scale);
    rx0 = rx0 > clipX ? rx0 : clipX;
    ry0 = ry0 > clipY ? ry0 : clipY;
    rx1 = rx1 < clipX + clipWidth ? rx1 : clipX + clipWidth;
    ry1 = ry1 < clipY + clipHeight ? ry1 : clipY + clipHeight;
    rx0 = rx0 < 0 ? 0 : rx0;
    ry0 = ry0 < 0 ? 0 : ry0;
    rx1 = rx1 > p->width ? p->width : rx1;
    ry1 = ry1 > p->height ? p->height : ry1;
    if (rx0 >= rx1 || ry0 >= ry1) {
        ok = true;
        goto done;
    }

    if (!buildPyramid(p, bitmap, (int)material->blur_levels))
        goto done;

    shadeJob job = { p, bitmap, NULL, NULL, rx0, ry0, rx1, ry1, rx1 - rx0 + 2, ry1 - ry0 + 2 };
    job.distance = malloc((size_t)job.sw * job.sh * sizeof(float));
    job.field = malloc((size_t)job.sw * job.sh * sizeof(sdf4));
    if (job.distance != NULL && job.field != NULL) {
        parallel(((size_t)job.sh + BAND - 1) / BAND, &job, fieldRows);
        parallel(((size_t)(ry1 - ry0) + BAND - 1) / BAND, &job, shadeRows);
        ok = true;
    }
    free(job.distance);
    free(job.field);
done:
    freePyramid(p);
    free(p);
    return ok;
}

static double roundedRectDistance(const PDGlassShape *s, double x, double y)
{
    double hw = s->width / 2, hh = s->height / 2, r = fmin(fmax(s->cornerRadius, 0), fmin(hw, hh));
    double qx = fabs(x - (s->x + hw)) - hw + r, qy = fabs(y - (s->y + hh)) - hh + r;

    return fmin(fmax(qx, qy), 0) + hypot(fmax(qx, 0), fmax(qy, 0)) - r;
}

typedef struct {
    PDGlassBitmap *bitmap;
    const PDGlassBitmap *layers;
    int layerCount;
    const PDGlassShape *shapes;
    const int *shapeLayers;
    int count;
    double scale, falloff;
    int x0, y0, x1, y1;
} blendJob;

static void blendRows(void *context, size_t band)
{
    const blendJob *job = context;
    int yEnd = job->y0 + (int)(band + 1) * BAND;

    for (int y = job->y0 + (int)band * BAND; y < yEnd && y < job->y1; y++) {
        uint32_t *out = row(job->bitmap, y);

        for (int x = job->x0; x < job->x1; x++) {
            double distance[MAX_SHAPES], nearest = INFINITY, weight[MAX_LAYERS] = { 0 }, total = 0, channel[4] = { 0 };
            double px = (x + 0.5) / job->scale, py = (y + 0.5) / job->scale;

            for (int i = 0; i < job->count; i++) {
                distance[i] = roundedRectDistance(&job->shapes[i], px, py);
                nearest = fmin(nearest, distance[i]);
            }
            for (int i = 0; i < job->count; i++)
                weight[job->shapeLayers[i]] += exp(-(distance[i] - nearest) / job->falloff);
            for (int l = 0; l < job->layerCount; l++)
                total += weight[l];
            for (int l = 0; l < job->layerCount; l++) {
                uint32_t word = row(&job->layers[l], y)[x];

                for (int c = 0; c < 4; c++)
                    channel[c] += weight[l] / total * (double)((word >> (8 * c)) & 0xff);
            }
            out[x] = 0;
            for (int c = 0; c < 4; c++) {
                long v = lround(channel[c]);

                out[x] |= (uint32_t)(v < 0 ? 0 : v > 255 ? 255 : v) << (8 * c);
            }
        }
    }
}

bool PDGlassBlendLayers(PDGlassBitmap *bitmap, const PDGlassBitmap *layers, int layerCount, const PDGlassShape *shapes,
                        const int *shapeLayers, int count, double scale, double smoothness, int clipX, int clipY,
                        int clipWidth, int clipHeight)
{
    blendJob job = { bitmap, layers, layerCount, shapes, shapeLayers, count, scale, fmax(smoothness, 8) * 0.25,
                     clipX < 0 ? 0 : clipX, clipY < 0 ? 0 : clipY, clipX + clipWidth, clipY + clipHeight };

    if (count < 1 || count > MAX_SHAPES || layerCount < 1 || layerCount > MAX_LAYERS || !(scale > 0))
        return false;
    for (int i = 0; i < count; i++)
        if (shapeLayers[i] < 0 || shapeLayers[i] >= layerCount)
            return false;
    for (int l = 0; l < layerCount; l++)
        if (layers[l].width != bitmap->width || layers[l].height != bitmap->height)
            return false;
    job.x1 = job.x1 > bitmap->width ? bitmap->width : job.x1;
    job.y1 = job.y1 > bitmap->height ? bitmap->height : job.y1;
    if (job.x0 >= job.x1 || job.y0 >= job.y1)
        return true;
    parallel(((size_t)(job.y1 - job.y0) + BAND - 1) / BAND, &job, blendRows);
    return true;
}
