// PDGlassMaterial.m - the Liquid Glass material: a recipe resolved into the uniforms the glass shading reads
// Copyright (c) 2026 The NextDarwin Project, SPDX-License-Identifier: MPL-2.0 OR BSD-2-Clause

// ported from liquid-glass-renderer (MIT) material/{recipe,spec,color,pack}.rs and shape.rs, byte for byte
#import "PDGlassRenderer.h"

#pragma STDC FP_CONTRACT OFF

#include <math.h>
#include <stdint.h>
#include <string.h>

static float f32_bits(uint32_t bits) { float f; memcpy(&f, &bits, 4); return f; }
static double f64_bits(uint64_t bits) { double d; memcpy(&d, &bits, 8); return d; }
static float clampf_(float v, float lo, float hi) { return v < lo ? lo : v > hi ? hi : v; }
static double clampd(double v, double lo, double hi) { return v < lo ? lo : v > hi ? hi : v; }

typedef float mat45[4][5];

static const mat45 TO_YCC = {
    { 0.2126f, 0.7152f, 0.0722f, 0.0f, 0.0f },
    { -0.1146f, -0.3854f, 0.5f, 0.0f, 0.5f },
    { 0.5f, -0.4542f, -0.0458f, 0.0f, 0.5f },
    { 0.0f, 0.0f, 0.0f, 1.0f, 0.0f },
};
static const mat45 FROM_YCC = {
    { 1.0f, 0.0f, 1.5748f, 0.0f, -0.7874f },
    { 1.0f, -0.187324f, -0.468124f, 0.0f, 0.327724f },
    { 1.0f, 1.8556f, 0.0f, 0.0f, -0.9278f },
    { 0.0f, 0.0f, 0.0f, 1.0f, 0.0f },
};

static void concatenate(const mat45 a, const mat45 b, mat45 out)
{
    static const int REGULAR[4] = { 3, 2, 1, 0 };
    static const int INNER[16][4] = {
        { 3, 2, 1, 0 }, { 3, 2, 1, 0 }, { 3, 2, 1, 0 }, { 3, 2, 1, 0 },
        { 3, 2, 1, 0 }, { 3, 2, 1, 0 }, { 3, 2, 1, 0 }, { 3, 1, 2, 0 },
        { 3, 2, 1, 0 }, { 3, 2, 1, 0 }, { 3, 2, 0, 1 }, { 3, 0, 2, 1 },
        { 3, 2, 1, 0 }, { 3, 1, 2, 0 }, { 3, 0, 2, 1 }, { 3, 0, 1, 2 },
    };
    static const int TRANSLATION[4][4] = { { 3, 2, 1, 0 }, { 2, 1, 3, 0 }, { 2, 0, 3, 1 }, { 0, 1, 3, 2 } };
    (void)REGULAR;
    mat45 r;
    for (int row = 0; row < 4; row++) {
        for (int col = 0; col < 5; col++) {
            float acc;
            if (col == 4) {
                acc = a[row][4];
                for (int i = 0; i < 4; i++) {
                    int k = TRANSLATION[row][i];
                    acc = fmaf(a[row][k], b[k][col], acc);
                }
            } else {
                const int *order = INNER[row * 4 + col];
                acc = a[row][order[0]] * b[order[0]][col];
                for (int i = 1; i < 4; i++) acc = fmaf(a[row][order[i]], b[order[i]][col], acc);
            }
            r[row][col] = acc;
        }
    }
    memcpy(out, r, sizeof r);
}

typedef struct { float white, black, saturation, fill[4]; } ycc;

static bool ycc_matrix(const ycc *c, mat45 out)
{
    if (!isfinite(c->white) || !isfinite(c->black) || !isfinite(c->saturation)) return false;
    for (int i = 0; i < 4; i++) if (!isfinite(c->fill[i])) return false;
    mat45 contrast = {
        { c->white - c->black, 0, 0, 0, c->black },
        { 0, 1, 0, 0, 0 },
        { 0, 0, 1, 0, 0 },
        { 0, 0, 0, 1, 0 },
    };
    float offset = (float)(0.5 - (double)c->saturation * 0.5);
    mat45 chroma = {
        { 1, 0, 0, 0, 0 },
        { 0, c->saturation, 0, 0, offset },
        { 0, 0, c->saturation, 0, offset },
        { 0, 0, 0, 1, 0 },
    };
    mat45 t1, t2;
    concatenate(contrast, TO_YCC, t1);
    concatenate(chroma, t1, t2);
    concatenate(FROM_YCC, t2, out);
    float factor = 1.0f - c->fill[3];
    for (int r = 0; r < 4; r++)
        for (int k = 0; k < 5; k++) out[r][k] *= factor;
    for (int r = 0; r < 3; r++) out[r][4] += c->fill[r];
    out[3][3] += c->fill[3];
    for (int r = 0; r < 4; r++)
        for (int k = 0; k < 5; k++)
            if (!isfinite(out[r][k])) return false;
    return true;
}

static void linear_fill_matrix(const float c[4], mat45 out)
{
    float f = 1.0f - c[3];
    mat45 m = {
        { f, 0, 0, 0, c[0] },
        { 0, f, 0, 0, c[1] },
        { 0, 0, f, 0, c[2] },
        { 0, 0, 0, 1, 0 },
    };
    memcpy(out, m, sizeof m);
}

typedef struct { float radius, lighten, darken, normal; } blur_fill;

enum { SCALE_CONSTANT, SCALE_CLAMPED };
typedef struct { int kind; double value; double in0, in1, out0, out1; } pscale;

static pscale constant(double v) { return (pscale){ SCALE_CONSTANT, v, 0, 0, 0, 0 }; }
static pscale clamped(double out0, double out1) { return (pscale){ SCALE_CLAMPED, 0, 64.0, 160.0, out0, out1 }; }

static double signed_length(double v)
{
    double l = sqrt(v * v);
    return v < 0.0 ? -l : l;
}

static double fraction(double value, double start, double end)
{
    const double MINIMUM_SPAN = 1.0 / 67108864.0;
    double span = signed_length(end - start);
    if (span <= MINIMUM_SPAN) return 0.0;
    return signed_length(value - start) / span;
}

static bool resolve_f32(pscale s, double dimension, float *out)
{
    if (!isfinite(dimension)) return false;
    if (s.kind == SCALE_CONSTANT) {
        *out = (float)s.value;
        return isfinite(*out);
    }
    float first = (float)s.out0, last = (float)s.out1;
    double t = fraction(dimension, s.in0, s.in1);
    bool increasing = first <= last;
    float base, limit;
    double tt = clampd(t, 0.0, 1.0);
    if (increasing) {
        base = first;
        limit = last;
    } else {
        base = last;
        limit = first;
        tt = 1.0 - tt;
    }
    float delta = limit - base;
    *out = base + delta * (float)tt;
    return isfinite(*out);
}

static bool resolve_f64(pscale s, double dimension, double *out)
{
    if (!isfinite(dimension)) return false;
    if (s.kind == SCALE_CONSTANT) {
        *out = s.value;
        return isfinite(*out);
    }
    double first = s.out0, last = s.out1;
    double t = fraction(dimension, s.in0, s.in1);
    bool increasing = first <= last;
    double base, limit, tt = clampd(t, 0.0, 1.0);
    if (increasing) {
        base = first;
        limit = last;
    } else {
        base = last;
        limit = first;
        tt = 1.0 - tt;
    }
    *out = base + (limit - base) * tt;
    return isfinite(*out);
}

enum { DIST_FIXED, DIST_INSET, DIST_OUTSET };
typedef struct { int kind; float value; } blur_distance;

typedef struct {
    float radius;
    float distances[4];
    float opacities[4];
    float opacity;
} blur;

typedef struct {
    double inner_height, inner_amount, outer_height, outer_amount;
    double outer_distances[2];
    float  outer_opacity;
} refraction;

typedef struct {
    double amount, height, blur_radius;
    float  opacity;
    float  distances[2];
} edge_bleed;

typedef struct {
    double amount, height, blur_radius, radius, inset;
    float  opacity;
    double vibrancy_contribution;
} shadow;

typedef struct {
    float         opacity;
    float         opacities[4];
    blur_distance distances[4];
    pscale        radius;
    bool          has_outer;
    float         outer_refraction_blur_radius;
} blur_spec;

static bool blur_resolve(const blur_spec *s, double minimum, double largest, blur *out)
{
    float r;
    if (!resolve_f32(s->radius, largest, &r)) return false;
    float radius = r * 2.0f;
    float opacities[4];
    memcpy(opacities, s->opacities, sizeof opacities);
    if (s->has_outer) {
        float outer = s->outer_refraction_blur_radius * 2.0f;
        float divisor = radius <= outer ? outer : radius;
        if (divisor == 0.0f) return false;
        for (int i = 0; i < 4; i++) {
            float numerator = i < 2 ? radius : outer;
            opacities[i] = (numerator * opacities[i]) / divisor;
        }
        radius = divisor;
    }
    float distances[4];
    for (int i = 0; i < 4; i++) {
        float value;
        blur_distance d = s->distances[i];
        if (d.kind == DIST_FIXED) {
            if (isnan(d.value)) return false;
            distances[i] = d.value;
            continue;
        } else if (d.kind == DIST_INSET) {
            value = -(d.value * (float)minimum);
        } else {
            value = d.value * (float)largest;
        }
        bool found = false;
        for (int j = i + 1; j < 4 && !found; j++)
            if (s->distances[j].kind == DIST_FIXED && s->distances[j].value < value) {
                value = s->distances[j].value;
                found = true;
            }
        for (int j = 0; j < i && !found; j++)
            if (s->distances[j].kind == DIST_FIXED && value < s->distances[j].value) {
                value = s->distances[j].value;
                found = true;
            }
        distances[i] = value;
    }
    out->radius = radius;
    memcpy(out->distances, distances, sizeof distances);
    memcpy(out->opacities, opacities, sizeof opacities);
    out->opacity = s->opacity;
    return isfinite(radius);
}

static void apply_clear_diffusion(blur_spec *s, float amount, blur_fill *fill)
{
    if (amount < 0.5f) {
        float factor = amount + amount;
        if (s->radius.kind == SCALE_CONSTANT) {
            s->radius.value = factor * (float)s->radius.value;
        } else {
            s->radius.out0 = (float)s->radius.out0 * factor;
            s->radius.out1 = (float)s->radius.out1 * factor;
        }
    } else if (amount > 0.5f) {
        float normal = (amount - 0.5f) + (amount - 0.5f);
        *fill = (blur_fill){ 16.0f, 0.0f, 0.0f, normal };
    }
}

typedef struct { double normalized, lower, upper; } bounded;

static double bounded_resolve(bounded b, double dimension)
{
    double computed = b.normalized * dimension;
    double value = computed >= b.lower ? computed : b.lower;
    return b.upper < value ? b.upper : value;
}

static float linear_srgb(float v)
{
    return v <= 0.04045f ? v / 12.92f : powf((v + 0.055f) / 1.055f, 2.4f);
}

static float original_decode(float value)
{
    float m = fabsf(value), linear;
    if (m <= f32_bits(0x3d25aee6)) linear = m * f32_bits(0x3d9e8391);
    else if (m == 1.0f) linear = 1.0f;
    else linear = powf(m * f32_bits(0x3f72a76f) + f32_bits(0x3d55891a), 2.4f);
    return value > 0.0f ? linear : -linear;
}

static float original_encode(float value)
{
    float m = fabsf(value), encoded;
    if (m <= f32_bits(0x3b4d2e1c)) encoded = m * 12.92f;
    else if (m == 1.0f) encoded = 1.0f;
    else encoded = powf(m, f32_bits(0x3ed55555)) * 1.055f - 0.055f;
    return value > 0.0f ? encoded : -encoded;
}

static float regular_dark_luma(const PDGlassRecipe *r, float upper)
{
    double size = r->dim_largest >= 0 ? r->dim_largest : r->dim_minimum >= 0 ? r->dim_minimum : 48.0;
    float t = clampf_(((float)size - 64.0f) / 40.0f, 0.0f, 1.0f);
    return upper + (0.6f - upper) * (1.0f - t);
}

static void regular_diffusion(blur_fill *fill, ycc *face, float *face_max_luma, float amount,
                              const PDGlassRecipe *r, bool dark)
{
    if (fabsf(amount - 0.5f) < f32_bits(0x39b504f3)) return;
    bool negative = amount < 0.5f;
    double x = amount;
    double t = negative ? x + x : (x - 0.5) + (x - 0.5);
    t = clampd(t, 0.0, 1.0);
    float low = (float)(1.0 - t), high = (float)t;
    float edge_mix = negative ? (0.9f * 0.75f) * low + 0.9f * high : 0.9f * high + 0.9f * low;
    if (dark) fill->darken = edge_mix;
    else fill->lighten = edge_mix;
    fill->normal = negative ? 0.5f * high : 0.5f * low + high;
    float red = face->fill[0], alpha = face->fill[3];
    float other = dark ? face->black : 1.0f;
    float a = negative ? 0.0f : 0.5f;
    float base_weight = negative ? high : low, other_weight = negative ? low : high;
    float encoded = original_encode(red);
    other = original_encode(original_decode(other));
    float c = original_decode(other * other_weight + encoded * base_weight);
    face->fill[0] = face->fill[1] = face->fill[2] = c;
    face->fill[3] = a * other_weight + alpha * base_weight;
    if (dark && negative) *face_max_luma = regular_dark_luma(r, 0.45f) * low + *face_max_luma * high;
}

PDGlassRecipe PDGlassRecipeDefault(PDGlassRole role, bool dark, double dimension)
{
    return (PDGlassRecipe){
        .role = role, .dark = dark, .dim_minimum = dimension, .dim_largest = dimension,
        .diffusion = 0.5f, .refraction_gain = 1.0,
    };
}

PDGlassLayerEffects PDGlassLayerEffectsDefault(void)
{
    return (PDGlassLayerEffects){ .specular = true };
}

uint32_t PDGlassBlurLevelCount(int w, int h, float s1)
{
    if (!isfinite(s1) || s1 < 0.0f || w < 1 || h < 1) return 1;
    float scaled = (float)((double)s1 * 1.6);
    uint32_t requested = 1;
    if (scaled != 0.0f) {
        float l = ceilf(log2f(scaled));
        if (l < 0.0f) l = 0.0f;
        requested = (uint32_t)l + 1;
        if (requested < 2) requested = 2;
    }
    unsigned m = (unsigned)(w > h ? w : h), capacity = 0;
    while (m) {
        capacity++;
        m >>= 1;
    }
    return requested < capacity ? requested : capacity;
}

static void put(uint8_t *buf, int offset, const float *values, int n)
{
    memcpy(buf + offset, values, (size_t)n * 4);
}

static float reciprocal(double v) { return (float)(1.0 / v); }

bool PDGlassHalfBits(float value, uint16_t *out)
{
    if (!isfinite(value) || fabsf(value) >= 65520.0f) return false;
    uint32_t bits;
    memcpy(&bits, &value, 4);
    uint16_t sign = (uint16_t)((bits >> 16) & 0x8000);
    int exponent = (int)((bits >> 23) & 0xff) - 127;
    uint32_t significand = (bits & 0x7fffff) | 0x800000;
    if (exponent < -25) {
        *out = sign;
        return true;
    }
    int extra = -14 - exponent;
    int shift = 13 + (extra > 0 ? extra : 0);
    uint32_t retained = significand >> shift;
    uint32_t round = (1u << (shift - 1)) - 1 + (retained & 1);
    uint32_t rounded = (significand + round) >> shift;
    int e = exponent + 14;
    uint32_t encoded = (uint32_t)(e > 0 ? e : 0) * 1024 + rounded;
    *out = (uint16_t)(sign | encoded);
    return true;
}

float PDGlassHalfFloat(uint16_t bits)
{
    uint32_t sign = ((uint32_t)bits & 0x8000) << 16;
    int exp = (bits >> 10) & 0x1f;
    uint32_t mant = bits & 0x03ff, out;
    if (exp == 0) {
        if (mant == 0) {
            out = sign;
        } else {
            float v = (float)mant * 5.9604644775390625e-8f;
            return sign ? -v : v;
        }
    } else if (exp == 31) {
        out = sign | 0x7f800000 | (mant << 13);
    } else {
        out = sign | ((uint32_t)(exp - 15 + 127) << 23) | (mant << 13);
    }
    float f;
    memcpy(&f, &out, 4);
    return f;
}

static bool pack_matrix(uint8_t *buf, int offset, const mat45 m)
{
    static const int COLUMNS[4] = { 0, 1, 2, 4 };
    for (int row = 0; row < 3; row++) {
        for (int c = 0; c < 4; c++) {
            uint16_t w;
            if (!PDGlassHalfBits(m[row][COLUMNS[c]], &w)) return false;
            memcpy(buf + offset + row * 8 + c * 2, &w, 2);
        }
    }
    return true;
}

typedef struct {
    double face_opacity;
    int    bleed_blend_mode;
    double shadow_offset[2];
    double ring_vertical_offset, ring_stroke_width, ring_radius, ring_opacity, ring_mask;
    int    holding_tone;
    float  headroom_fraction;
    double sdr_shadow_distances[2];
    double aberration_amount, aberration_height, aberration_offset, aberration_angle;
    double sdr_white_value, clamp_limit;
    float  clamp_override, context_gamma;
    int    preserve_hue;
    bool   force_preserve_hue;
    double hl_height, hl_angle, hl_spread, hl_spread_sdr, hl_amount, hl_effect_offset, hl_color_bias;
} effects;

typedef struct {
    blur       blur;
    refraction refraction;
    edge_bleed edge;
    shadow     shadow;
    bool       has_fill;
    blur_fill  fill;
    mat45      face, bleed, shadow_m;
    effects    fx;
    int        src_w, src_h;
    float      scale;
    float      shadow_face_opacity, max_luma_complement;
} params;

static bool pack_parameters(uint8_t *u, uint8_t *ext, const params *p)
{
    const blur *b = &p->blur;
    const refraction *r = &p->refraction;
    const edge_bleed *e = &p->edge;
    const shadow *s = &p->shadow;
    float scale = p->scale;
    if (scale <= 0.0f) return false;
    float o[4];
    for (int i = 0; i < 4; i++) o[i] = b->opacities[i] * b->opacity;
    put(u, 160, (float[]){ o[0], o[0] - o[1], o[1] - o[2], o[2] - o[3] }, 4);
    put(u, 176, b->distances, 4);
    float radius = e->opacity > 0.0f ? (float)(e->blur_radius * 0.5) : 0.0f;
    put(u, 16, (float[]){ (float)r->inner_amount, reciprocal(r->inner_height), (float)r->outer_amount,
                          reciprocal(r->outer_height), (float)r->outer_distances[0], (float)r->outer_distances[1],
                          (b->radius * 0.5f) * scale, radius * scale, (float)e->amount, reciprocal(e->height),
                          (float)s->amount, reciprocal(s->height) }, 12);
    double contribution = s->opacity > 0.0f ? s->vibrancy_contribution : 0.0;
    radius = contribution > 0.0 ? (float)(s->blur_radius * 0.5) : 0.0f;
    put(u, 72, (float[]){ radius * scale, reciprocal(s->radius) }, 2);
    put(u, 152, (float[]){ (float)contribution, p->shadow_face_opacity }, 2);
    put(u, 192, (float[]){ e->distances[0], e->distances[1], clampf_(e->opacity, 0, 1) }, 3);
    put(u, 216, (float[]){ (float)s->inset, clampf_(s->opacity, 0, 1), r->outer_opacity }, 3);
    if (p->has_fill) {
        const blur_fill *f = &p->fill;
        float light = clampf_(f->lighten, 0, 1), dark = clampf_(f->darken, 0, 1), normal = clampf_(f->normal, 0, 1);
        bool active = light > 0.0f || dark > 0.0f || normal > 0.0f;
        float sum = light + dark;
        if (sum > 1.0f) {
            light /= sum;
            dark /= sum;
        }
        float fr = active ? (f->radius * 0.5f) * scale : 0.0f;
        put(u, 292, (float[]){ fr, light, dark, normal }, 4);
        ext[21] = active;
    }
    return true;
}

static bool pack_effects(uint8_t *u, uint8_t *ext, const params *p)
{
    const effects *e = &p->fx;
    if (!isfinite(e->context_gamma) || e->context_gamma <= 0.0f) return false;
    float a = 1, b = 0, c = 0, d = 1;
    float w = (float)p->src_w, h = (float)p->src_h, scale = p->scale;
    float displacement[4] = { a * scale / w, c * scale / w, b * scale / h, d * scale / h };
    float oscale = -p->scale;
    double sx = e->shadow_offset[0], sy = e->shadow_offset[1];
    float x = (float)fma((double)c, sy, (double)a * sx);
    float y = (float)fma((double)b, sx, (double)d * sy);
    float vertical = oscale * (float)e->ring_vertical_offset;
    put(u, 0, displacement, 4);
    put(u, 64, (float[]){ x * oscale / w, y * oscale / h }, 2);
    put(u, 240, (float[]){ c * vertical / w, d * vertical / h }, 2);
    float bleed0 = e->bleed_blend_mode == 0 ? -1.0f : 1.0f, bleed1 = e->bleed_blend_mode == 0 ? 1.0f : 0.0f;
    put(u, 204, (float[]){ (float)clampd(e->face_opacity, 0, 1), bleed0, bleed1 }, 3);
    float holding = e->holding_tone == 0 ? 0.0f : 1.0f - e->headroom_fraction;
    float distance = (float)e->sdr_shadow_distances[0];
    float delta = (float)(e->sdr_shadow_distances[1] - (double)distance);
    float inverse = fabsf(delta) < 0.0001f ? 10000.0f : reciprocal((double)delta);
    put(u, 228, (float[]){ holding, distance, inverse }, 3);
    put(u, 248, (float[]){ (float)e->ring_stroke_width, (float)e->ring_radius, (float)clampd(e->ring_opacity, 0, 1),
                           (float)e->ring_mask }, 4);
    float spread = (float)e->hl_spread, spread_sdr = (float)e->hl_spread_sdr;
    float angle = fmaf(spread - spread_sdr, e->headroom_fraction, spread_sdr);
    float amount = (float)(1.0 / e->hl_amount - 2.0);
    put(u, 264, (float[]){ (float)sin(e->hl_angle), -(float)cos(e->hl_angle), (float)e->hl_height, cosf(angle), amount,
                           (float)e->hl_effect_offset, (float)e->hl_color_bias }, 7);
    float ab = (float)e->aberration_angle;
    put(u, 308, (float[]){ (float)e->aberration_amount, cosf(ab), sinf(ab) }, 3);
    float limit = e->clamp_override == 0.0f ? (float)e->clamp_limit : e->clamp_override;
    float clamp = powf(limit, 1.0f / e->context_gamma);
    put(ext, 0, (float[]){ reciprocal(e->aberration_height), (float)e->aberration_offset, (float)e->sdr_white_value, clamp,
                           p->max_luma_complement }, 5);
    float offset = (float)e->hl_effect_offset;
    ext[20] = e->force_preserve_hue || e->preserve_hue != 0;
    ext[22] = offset < 0.0f && (double)fabsf((float)e->hl_height + offset) < 0.001;
    ext[23] = offset < 0.0f;
    ext[24] = (float)e->hl_color_bias != 0.0f;
    return true;
}

static bool pack_background(const params *p, double refraction_gain, bool has_key_fill, float key_fill,
                            PDGlassMaterial *out)
{
    memset(out->uniforms, 0, sizeof out->uniforms);
    memset(out->extension, 0, sizeof out->extension);
    if (!pack_parameters(out->uniforms, out->extension, p) || !pack_effects(out->uniforms, out->extension, p) ||
        !pack_matrix(out->uniforms, 80, p->face) || !pack_matrix(out->uniforms, 104, p->bleed) ||
        !pack_matrix(out->uniforms, 128, p->shadow_m))
        return false;
    if (!isfinite(refraction_gain) || (has_key_fill && !isfinite(key_fill))) return false;
    double amounts[2] = { p->refraction.inner_amount, p->refraction.outer_amount };
    for (int i = 0; i < 2; i++) {
        float amount = (float)((double)(float)amounts[i] * refraction_gain);
        put(out->uniforms, 16 + 8 * i, &amount, 1);
    }
    if (has_key_fill) put(out->uniforms, 280, &key_fill, 1);
    for (int off = 0; off < 320; off += 4) {
        if (off >= 80 && off < 152) continue;
        float v;
        memcpy(&v, out->uniforms + off, 4);
        bool allow_inf = off == 20 || off == 28 || off == 52 || off == 60 || off == 76 || off == 280;
        if (isnan(v) || (isinf(v) && !allow_inf)) return false;
    }
    for (int i = 0; i < 5; i++) {
        float v;
        memcpy(&v, out->extension + i * 4, 4);
        if (isnan(v) || (i != 0 && isinf(v))) return false;
    }
    return true;
}

bool PDGlassMaterialLerp(const PDGlassMaterial *a, const PDGlassMaterial *b, float t, PDGlassMaterial *out)
{
    if (!isfinite(t)) return false;
    t = clampf_(t, 0, 1);
    if (t <= 0.0f) {
        *out = *a;
        return true;
    }
    if (t >= 1.0f) {
        *out = *b;
        return true;
    }
    PDGlassMaterial m = *a;
    m.blur_levels = a->blur_levels > b->blur_levels ? a->blur_levels : b->blur_levels;
#define LERP(va, vb) ((va) == (vb) ? (va) : (isinf(va) || isinf(vb)) ? (t < 0.5f ? (va) : (vb)) : (va) + ((vb) - (va)) * t)
    for (int off = 0; off < 320; off += 4) {
        if (off >= 80 && off < 152) continue;
        float va, vb, v;
        memcpy(&va, a->uniforms + off, 4);
        memcpy(&vb, b->uniforms + off, 4);
        v = LERP(va, vb);
        memcpy(m.uniforms + off, &v, 4);
    }
    float light, dark, normal;
    memcpy(&light, m.uniforms + 296, 4);
    memcpy(&dark, m.uniforms + 300, 4);
    memcpy(&normal, m.uniforms + 304, 4);
    light = fmaxf(light, 0);
    dark = fmaxf(dark, 0);
    normal = fmaxf(normal, 0);
    float sum = light + dark;
    if (sum > 1.0f) {
        light /= sum;
        dark /= sum;
        memcpy(m.uniforms + 296, &light, 4);
        memcpy(m.uniforms + 300, &dark, 4);
    }
    for (int step = 0; step < 36; step++) {
        int off = 80 + step * 2;
        uint16_t wa, wb, w;
        memcpy(&wa, a->uniforms + off, 2);
        memcpy(&wb, b->uniforms + off, 2);
        float va = PDGlassHalfFloat(wa), vb = PDGlassHalfFloat(wb), v = LERP(va, vb);
        if (!PDGlassHalfBits(v, &w)) return false;
        memcpy(m.uniforms + off, &w, 2);
    }
    for (int i = 0; i < 5; i++) {
        float va, vb, v;
        memcpy(&va, a->extension + i * 4, 4);
        memcpy(&vb, b->extension + i * 4, 4);
        v = LERP(va, vb);
        memcpy(m.extension + i * 4, &v, 4);
    }
#undef LERP
    m.extension[20] = t < 0.5f ? a->extension[20] : b->extension[20];
    m.extension[21] = light > 0.0f || dark > 0.0f || normal > 0.0f;
    for (int f = 22; f < 28; f++) m.extension[f] = t < 0.5f ? a->extension[f] : b->extension[f];
    *out = m;
    return true;
}

bool PDGlassMaterialBuild(const PDGlassRecipe *rc, int px_w, int px_h, float scale,
                         const PDGlassLayerEffects *fx, PDGlassMaterial *out)
{
    if (px_w < 1 || px_h < 1 || px_w > 16384 || px_h > 16384) return false;
    if (!isfinite(scale) || scale <= 0.0f) return false;
    if (!(rc->diffusion >= 0.0f && rc->diffusion <= 1.0f)) return false;
    if (rc->has_tint)
        for (int i = 0; i < 4; i++)
            if (!(rc->tint[i] >= 0.0f && rc->tint[i] <= 1.0f)) return false;

    PDGlassRole role = rc->role;
    bool dock = role == PDGlassRoleDock, clear = role == PDGlassRoleClear, app_icons = role == PDGlassRoleAppIcons;
    bool popover = role == PDGlassRolePopover, regular = role == PDGlassRoleRegular || popover;
    bool dark = rc->dark;
    double minimum = rc->dim_minimum >= 0 ? rc->dim_minimum : 48.0;
    double largest = rc->dim_largest >= 0 ? rc->dim_largest : minimum;
    if (!isfinite(minimum) || !isfinite(largest)) return false;

    double ih, ia, oh, oa;
    switch (role) {
    case PDGlassRoleDock: ih = 0.08; ia = -0.18; oh = 0.13; oa = 0.42; break;
    case PDGlassRoleClear: ih = 0.36; ia = -0.65; oh = 0.125; oa = 0.2; break;
    case PDGlassRoleAppIcons: ih = 0.15; ia = -0.65; oh = 0.13; oa = 0.35; break;
    default: ih = 0.25; ia = -0.5; oh = 0.2; oa = 0.25; break;
    }

    blur_spec bs = {
        .opacity = 1.0f, .opacities = { 1.0f, 0.5f, 0.5f, 1.0f },
        .distances = { { DIST_INSET, 0.5f }, { DIST_FIXED, -1.0f }, { DIST_FIXED, 0.0f }, { DIST_FIXED, 0.0f } },
        .radius = dock ? constant(1.5) : regular ? clamped(0.0, 4.0) : clear ? constant(0.75) : constant(2.0),
        .has_outer = regular, .outer_refraction_blur_radius = 5.0f,
    };
    bounded b_ih = { ih, 0.0, 20.0 }, b_ia = { ia, -60.0, INFINITY };
    bounded b_oh = { oh, regular ? 16.0 : -INFINITY, INFINITY }, b_oa = { oa, regular ? 16.0 : -INFINITY, INFINITY };
    float outer_opacity = regular ? 0.6f : dock ? 0.2f : 0.0f;
    pscale edge_opacity = regular ? clamped(0.0, dark ? 0.8 : 0.5) : constant(0.0);
    double edge_max_blur = regular ? 160.0 : 120.0;
    double sh_height = regular ? 0.0 : 0.4, sh_amount = regular ? 0.0 : 0.625, sh_blur = regular ? 0.0 : 40.0;
    pscale sh_opacity = regular ? clamped(0.04, dark ? 0.6 : 0.4) : constant(0.0);
    pscale sh_radius = regular ? clamped(4.0, 24.0) : constant(24.0);
    blur_fill fill = { 0, 0, 0, 0 };

    ycc face;
    if (app_icons && dark) face = (ycc){ 0.30f, 0.05f, 0.80f, { 0, 0, 0, 0 } };
    else if (app_icons) face = (ycc){ 0.80f, 0.12f, 1.20f, { 0, 0, 0, 0 } };
    else if (dock && dark) face = (ycc){ 0.92f, 0.05f, 1.25f, { 0, 0, 0, 0.02f } };
    else if (dock) face = (ycc){ 0.9f, 0.15f, 1.25f, { 1, 1, 1, 0 } };
    else if (dark) face = (ycc){ 1.125f, 0.125f, 1.3f, { 0, 0, 0, 0 } };
    else face = (ycc){ 1.03f, 0.4f, 1.2f, { 1, 1, 1, 0.2f } };
    float face_max_luma = dock && dark ? 0.75f : popover && !dark ? 0.94f : 1.0f;

    if (regular) {
        fill = dark ? (blur_fill){ 16.0f, 0.0f, 0.9f, 0.5f } : (blur_fill){ 16.0f, 0.9f, 0.0f, 0.5f };
        if (dark) face_max_luma = regular_dark_luma(rc, 0.35f);
        regular_diffusion(&fill, &face, &face_max_luma, rc->diffusion, rc, dark);
    } else {
        apply_clear_diffusion(&bs, rc->diffusion, &fill);
    }

    params p;
    memset(&p, 0, sizeof p);
    if (!blur_resolve(&bs, minimum, largest, &p.blur)) return false;
    p.refraction = (refraction){
        bounded_resolve(b_ih, minimum), bounded_resolve(b_ia, minimum),
        bounded_resolve(b_oh, largest), bounded_resolve(b_oa, largest),
        { -1.0, 0.0 }, outer_opacity,
    };
    double edge_radius = 0.35 * largest;
    p.edge.blur_radius = edge_radius < edge_max_blur ? edge_radius : edge_max_blur;
    p.edge.amount = 0.35 * largest;
    p.edge.height = 0.35 * largest;
    if (!resolve_f32(edge_opacity, largest, &p.edge.opacity)) return false;
    p.edge.distances[0] = 1.0f;
    p.edge.distances[1] = 0.0f;
    p.shadow.amount = fmin(sh_amount * largest, 75.0);
    p.shadow.height = sh_height * largest;
    p.shadow.blur_radius = sh_blur;
    if (!resolve_f64(sh_radius, largest, &p.shadow.radius)) return false;
    p.shadow.inset = 0.0;
    if (!resolve_f32(sh_opacity, largest, &p.shadow.opacity)) return false;
    p.shadow.vibrancy_contribution = 0.0;
    p.has_fill = fill.radius != 0.0f || fill.lighten != 0.0f || fill.darken != 0.0f || fill.normal != 0.0f;
    p.fill = fill;

    if (fx->has_shadow_opacity) {
        if (!(fx->shadow_opacity >= 0.0f && fx->shadow_opacity <= 1.0f)) return false;
        p.shadow.opacity = fx->shadow_opacity;
    }
    if (fx->has_blur_radius) {
        if (!isfinite(fx->blur_radius) || fx->blur_radius < 0.0f) return false;
        p.blur.radius = fx->blur_radius;
    }
    if (fx->has_refraction_depth) {
        if (!(fx->refraction_depth >= 0.0 && fx->refraction_depth <= 1.0)) return false;
        p.refraction.inner_height *= fx->refraction_depth * 2.0;
        p.refraction.outer_height *= fx->refraction_depth * 2.0;
    }
    if (popover) p.refraction.inner_height = 5.0;
    if (p.blur.radius == 0.0f) p.blur.opacity = 0.0f;
    else if (p.blur.opacity == 0.0f) p.blur.radius = 0.0f;
    if (p.edge.opacity == 0.0f) p.edge.blur_radius = 0.0;
    if (p.shadow.opacity == 0.0f) {
        p.shadow.blur_radius = 0.0;
        p.shadow.radius = 0.0;
        p.shadow.vibrancy_contribution = 0.0;
    }
    float fill_radius = p.has_fill ? p.fill.radius : 0.0f;
    float radius = fmaxf(p.blur.radius, fill_radius) * 0.5f * scale;
    out->blur_levels = PDGlassBlurLevelCount(px_w, px_h, radius);

    float tint[4] = { 0, 0, 0, 0 };
    bool has_tint = rc->has_tint && !dock;
    if (has_tint) {
        float a = rc->tint[3];
        tint[0] = linear_srgb(rc->tint[0]) * a;
        tint[1] = linear_srgb(rc->tint[1]) * a;
        tint[2] = linear_srgb(rc->tint[2]) * a;
        tint[3] = a;
    }
    if (clear) {
        linear_fill_matrix(tint, p.face);
    } else {
        float alpha = face.fill[3];
        for (int i = 0; i < 3; i++) face.fill[i] *= alpha;
        if (has_tint)
            for (int i = 0; i < 4; i++)
                face.fill[i] = (float)((double)face.fill[i] * (1.0 - (double)tint[3]) + (double)tint[i]);
        if (!ycc_matrix(&face, p.face)) return false;
    }
    ycc sm = { 1.0f, 0.0f, regular ? 1.0f : 1.2f, { 0, 0, 0, popover ? 0.3f : 0.0f } };
    if (!ycc_matrix(&sm, p.shadow_m)) return false;
    if (popover) {
        ycc bm = dark ? (ycc){ 0.5f, 0.125f, 1.0f, { 0, 0, 0, 0 } } : (ycc){ 1.0f, 0.9f, 1.2f, { 0, 0, 0, 0 } };
        if (!ycc_matrix(&bm, p.bleed)) return false;
    } else {
        memcpy(p.bleed, p.face, sizeof p.face);
    }

    p.src_w = px_w;
    p.src_h = px_h;
    p.scale = scale;
    double spread, spread_sdr;
    if (dock) {
        spread = 2.0943951023931953;
        spread_sdr = 1.3089969389957472;
    } else if (regular && !dark) {
        spread = 1.6755160819145565;
        spread_sdr = 1.8500490071139892;
    } else {
        spread = spread_sdr = 1.3089969389957472;
    }
    p.fx = (effects){
        .face_opacity = 1.0, .bleed_blend_mode = 1, .shadow_offset = { 0.0, 8.0 },
        .sdr_shadow_distances = { -2.5, -1.5 },
        .aberration_amount = fx->has_aberration_amount ? fx->aberration_amount : 0.1,
        .aberration_height = fx->has_aberration_height ? fx->aberration_height : 20.0,
        .aberration_offset = 0.0, .aberration_angle = 0.7, .sdr_white_value = 1.0, .clamp_limit = 1.0,
        .clamp_override = 0.0f, .context_gamma = 2.2f,
        .hl_height = fx->specular ? (app_icons ? 0.5 : 1.0) : 0.0,
        .hl_angle = 1.5707963267948966, .hl_spread = spread, .hl_spread_sdr = spread_sdr, .hl_amount = 0.4,
        .hl_effect_offset = fx->has_highlight_offset ? fx->highlight_offset : (app_icons ? -0.5 : -1.0),
        .hl_color_bias = -0.25,
    };
    p.shadow_face_opacity = 0.0f;
    p.max_luma_complement = 1.0f - face_max_luma;

    double gain = dock ? 1.0 : rc->refraction_gain;
    bool kf = dock ? false : rc->has_key_fill;
    return pack_background(&p, gain, kf, rc->key_fill, out);
}

bool PDGlassAffineRectangle(double extent_w, double extent_h, const double origin[2], const double size[2],
                           const double radii_in[4], bool continuous, const double affine[6], PDGlassGeometry *out)
{
    if (!(isfinite(extent_w) && extent_w > 0 && isfinite(extent_h) && extent_h > 0)) return false;
    for (int i = 0; i < 2; i++)
        if (!isfinite(origin[i]) || !(isfinite(size[i]) && size[i] > 0)) return false;
    for (int i = 0; i < 6; i++)
        if (!isfinite(affine[i])) return false;
    for (int i = 0; i < 4; i++)
        if (!isfinite(radii_in[i]) || fabs(radii_in[i]) > 1.0e6) return false;

    float a = (float)affine[0], b = (float)affine[1], c = (float)affine[2], d = (float)affine[3];
    float determinant = fmaf(d, a, -(c * b));
    float row_a = sqrtf(fmaf(c, c, a * a)), row_b = sqrtf(fmaf(d, d, b * b));
    float inverse_reach = 1.0f / fmaxf(row_a, row_b);
    float metric = determinant * inverse_reach;
    if (!(metric > 0.0f && metric <= 1.0e6f)) return false;
    float normal[4] = { d * inverse_reach, -(b * inverse_reach), -(c * inverse_reach), a * inverse_reach };
    float radii[4];
    for (int i = 0; i < 4; i++) radii[i] = fmaxf((float)radii_in[i], 0.01f);
    float extent[2] = { (float)(size[0] * (double)metric) * 0.5f, (float)(size[1] * (double)metric) * 0.5f };
    bool equal = radii[1] == radii[0] && radii[2] == radii[0] && radii[3] == radii[0];
    float mode, packed[4];
    if (equal) {
        float radius = radii[0] * metric;
        float blend[2] = { 1.0f, 1.0f };
        if (continuous) {
            double negative = f64_bits(0xbff721e8a7a4b61bull), positive = f64_bits(0x400721e8a7a4b61bull);
            double maximum = (double)radius * 1.528665;
            for (int i = 0; i < 2; i++)
                blend[i] = (float)clampd((double)(extent[i] * 2.0f) * negative / maximum + positive, 0.0, 1.0);
        }
        mode = 4.0f;
        packed[0] = blend[0];
        packed[1] = blend[1];
        packed[2] = radius;
        packed[3] = 0.0f;
    } else {
        float sign = continuous ? -1.0f : 1.0f;
        mode = 5.0f;
        for (int i = 0; i < 4; i++) packed[i] = radii[i] * metric * sign;
    }
    float values[3][4] = {
        { extent[0], extent[1], mode, 0.0f },
        { normal[0], normal[1], normal[2], normal[3] },
        { packed[0], packed[1], packed[2], packed[3] },
    };
    double cx = origin[0] + size[0] / 2.0, cy = origin[1] + size[1] / 2.0;
    double P = normal[0], Q = normal[1], R = normal[2], S = normal[3], m = metric;
    double tx = affine[4], ty = affine[5];
    float transform[2][3] = {
        { (float)(P * extent_w), (float)(R * extent_h), (float)(-(P * tx + R * ty) - m * cx) },
        { (float)(Q * extent_w), (float)(S * extent_h), (float)(-(Q * tx + S * ty) - m * cy) },
    };
    for (int i = 0; i < 3; i++)
        for (int j = 0; j < 4; j++)
            if (!isfinite(values[i][j])) return false;
    for (int i = 0; i < 2; i++)
        for (int j = 0; j < 3; j++)
            if (!isfinite(transform[i][j])) return false;
    memcpy(out->values, values, sizeof values);
    memcpy(out->transform, transform, sizeof transform);
    return true;
}
