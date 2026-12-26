// PDGlassRenderer.h - Liquid Glass: the material, and the renderer that refracts a backdrop through glass shapes
// Copyright (c) 2026 The NextDarwin Project, SPDX-License-Identifier: MPL-2.0 OR BSD-2-Clause

#ifndef PDGLASSRENDERER_H
#define PDGLASSRENDERER_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

typedef enum {
    PDGlassRoleDock,
    PDGlassRoleRegular,
    PDGlassRoleClear,
    PDGlassRolePopover,
    PDGlassRoleAppIcons,
} PDGlassRole;

typedef struct {
    PDGlassRole role;
    bool        dark;
    double      dim_minimum, dim_largest;
    float       diffusion;
    bool        has_tint;
    float       tint[4];
    double      refraction_gain;
    bool        has_key_fill;
    float       key_fill;
} PDGlassRecipe;

typedef struct {
    bool   specular;
    bool   has_highlight_offset;
    double highlight_offset;
    bool   has_shadow_opacity;
    float  shadow_opacity;
    bool   has_blur_radius;
    float  blur_radius;
    bool   has_refraction_depth;
    double refraction_depth;
    bool   has_aberration_amount;
    double aberration_amount;
    bool   has_aberration_height;
    double aberration_height;
} PDGlassLayerEffects;

typedef struct {
    uint8_t  uniforms[320];
    uint8_t  extension[28];
    uint32_t blur_levels;
} PDGlassMaterial;

typedef struct {
    float values[3][4];
    float transform[2][3];
} PDGlassGeometry;

PDGlassRecipe       PDGlassRecipeDefault(PDGlassRole role, bool dark, double dimension);
PDGlassLayerEffects PDGlassLayerEffectsDefault(void);

bool PDGlassMaterialBuild(const PDGlassRecipe *recipe, int px_w, int px_h, float scale,
                          const PDGlassLayerEffects *effects, PDGlassMaterial *out);
bool PDGlassMaterialLerp(const PDGlassMaterial *a, const PDGlassMaterial *b, float t, PDGlassMaterial *out);
uint32_t PDGlassBlurLevelCount(int w, int h, float s1);

bool PDGlassAffineRectangle(double extent_w, double extent_h, const double origin[2], const double size[2],
                            const double radii[4], bool continuous, const double affine[6], PDGlassGeometry *out);

bool  PDGlassHalfBits(float value, uint16_t *out);
float PDGlassHalfFloat(uint16_t bits);

// a rounded rectangle of glass in points, y growing downwards from the bitmap's top row
typedef struct {
    double x, y, width, height;
    double cornerRadius;
} PDGlassShape;

// how the shapes are drawn: the role, the appearance, a tint in sRGB with straight alpha
typedef struct {
    PDGlassRole role;
    bool        dark;
    bool        hasTint;
    float       tint[4];
    float       diffusion;
} PDGlassStyle;

// premultiplied 32 bit pixels as AppKit's bitmap contexts hold them (alpha first, host order), row 0 at the top
typedef struct {
    uint32_t *pixels;
    int       width, height;
    size_t    bytesPerRow;
} PDGlassBitmap;

// how far past the shapes' bounds the glass draws (its shadow), and how much more backdrop the refraction reads, in points
void PDGlassExtents(const PDGlassShape *shapes, int count, double scale, const PDGlassStyle *style, double *reach, double *margin);

// the material the shapes are drawn with in a bitmap of width x height pixels at scale pixels per point
bool PDGlassMaterialForShapes(const PDGlassShape *shapes, int count, int width, int height, double scale,
                              const PDGlassStyle *style, PDGlassMaterial *out);

// mean luminance of the backdrop under the shapes, 0 to 1, what adaptive glass reads to pick light or dark
double PDGlassBackdropLuminance(const PDGlassBitmap *bitmap, const PDGlassShape *shapes, int count, double scale);

// replaces the bitmap's pixels with the glass drawn over them: the shapes merged where they are within smoothness
// points of each other, refracting and blurring what the bitmap held; only pixels in the clip rect are written
bool PDGlassComposite(PDGlassBitmap *bitmap, double scale, const PDGlassShape *shapes, int count, double smoothness,
                      const PDGlassMaterial *material, int clipX, int clipY, int clipWidth, int clipHeight);

// writes into the bitmap's clip a mix of layers, the same backdrop composited with the material of each of several styles:
// each pixel takes from the layer of every shape by how near it is to the shape, so glass of different tints merges,
// one tint running into the other where the shapes join; shapeLayers gives each shape's layer
bool PDGlassBlendLayers(PDGlassBitmap *bitmap, const PDGlassBitmap *layers, int layerCount, const PDGlassShape *shapes,
                        const int *shapeLayers, int count, double scale, double smoothness, int clipX, int clipY,
                        int clipWidth, int clipHeight);

// whether there is a GPU device the passes below run on, not turned off by PD_GLASS_CPU
bool PDGlassGPUAvailable(void);

// what PDGlassComposite and PDGlassBlendLayers do, on the GPU of Onyx2D's shared device: the backdrop is uploaded, each
// layer's material shades the shapes and the layers are mixed, shapeLayers giving each shape's layer (NULL with one).
// The clip of the result, in a texture of the bitmap's size with its first row the top, is left on the device until the
// next call; false where there is no device or it cannot do it, and the caller draws on the CPU
bool PDGlassCompositeGPU(const PDGlassBitmap *backdrop, double scale, const PDGlassShape *shapes, const int *shapeLayers, int count,
                         const PDGlassMaterial *materials, int layerCount, double smoothness, int clipX, int clipY, int clipWidth,
                         int clipHeight, unsigned *texture);

// the same with the backdrop already on the device: a texture of width x height with its first row the top, as a GPU
// context's (O2GLESContextTexture) is
bool PDGlassCompositeTextureGPU(unsigned backdrop, int width, int height, double scale, const PDGlassShape *shapes,
                                const int *shapeLayers, int count, const PDGlassMaterial *materials, int layerCount, double smoothness,
                                int clipX, int clipY, int clipWidth, int clipHeight, unsigned *texture);

// the clip of a texture PDGlassCompositeGPU or PDBackgroundExtensionGPU left, read back into the bitmap
bool PDGlassReadGPU(unsigned texture, PDGlassBitmap *bitmap, int clipX, int clipY, int clipWidth, int clipHeight);

// a strip of NSBackgroundExtensionView on the GPU. content, contentWidth x contentHeight with its first row the top, lies at
// contentX, contentY among the view's pixels, counted from the top left; it is reflected across its edges, blurred by three
// box passes of radius pixels within box, and mixed from sharp at the content's edge to the blurred copy 3 radii out.
// Rects are x0, y0, x1, y1. The strip's pixels are left in a texture the size of box, its first row the box's top, until
// the next call
bool PDBackgroundExtensionGPU(unsigned content, int contentWidth, int contentHeight, int contentX, int contentY, const int box[4],
                              const int strip[4], int radius, unsigned *texture);

#endif
