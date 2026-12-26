// PDGlassRendererGLES.m - Liquid Glass drawn on the GPU: the software renderer's passes as OpenGL ES 3.0 shaders
// Copyright (c) 2026 The NextDarwin Project, SPDX-License-Identifier: MPL-2.0 OR BSD-2-Clause

// The passes of PDGlassRenderer.m on Onyx2D's shared GLES device. The backdrop is uploaded once, decoded to linear
// premultiplied half floats and blurred down a mip chain with blur-agx2's taps; each material then shades the glass in
// one fragment pass, sdf-probe, sdf-union and background-all together, and the layers of different tints are mixed. sRGB
// goes through the software renderer's own tables and its 8 bit rounding, so the two agree but for the half float
// pyramid and the GPU's sampling. The result stays in a texture of the device, for the window to draw without a read back.
// NSBackgroundExtensionView's reflected, blurred strips are worked out here too, with the same integer box passes.
#import "PDGlassRenderer.h"
#import <Onyx2D/O2GLESDevice.h>

#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define MAX_SHAPES 64
#define MAX_LAYERS 8
#define MAX_LEVELS 16
#define OUTPUT_RESULT MAX_LAYERS

#define GL_RGBA 0x1908
#define GL_RGBA16F 0x881A
#define GL_SRGB8_ALPHA8 0x8C43
#define GL_HALF_FLOAT 0x140B
#define GL_R32F 0x822E
#define GL_RGBA32F 0x8814
#define GL_LINEAR 0x2601
#define GL_LINEAR_MIPMAP_LINEAR 0x2703
#define GL_TEXTURE_WRAP_S 0x2802
#define GL_TEXTURE_WRAP_T 0x2803
#define GL_CLAMP_TO_EDGE 0x812F
#define GL_TEXTURE_BASE_LEVEL 0x813C
#define GL_TEXTURE_MAX_LEVEL 0x813D
#define GL_MAX_TEXTURE_SIZE 0x0D33

static const char *vertexSource =
    "#version 300 es\n"
    "void main() {\n"
    "  vec2 c = vec2(float(gl_VertexID & 1), float((gl_VertexID >> 1) & 1));\n"
    "  gl_Position = vec4(c * 2.0 - 1.0, 0.0, 1.0);\n"
    "}\n";

#define FRAGMENT_PROLOGUE                                                                                                      \
    "#version 300 es\n"                                                                                                        \
    "precision highp float;\n"                                                                                                 \
    "precision highp int;\n"                                                                                                   \
    "precision highp sampler2D;\n"                                                                                             \
    "out vec4 color;\n"

// the bitmap's bytes as linear premultiplied colour, unpremultiplied and decoded as unpackPixel does
static const char *decodeSource = FRAGMENT_PROLOGUE
    "uniform sampler2D backdrop;\n"
    "uniform sampler2D decodeTable;\n"
    "uniform int swapped;\n"
    "void main() {\n"
    "  vec4 t = texelFetch(backdrop, ivec2(gl_FragCoord.xy), 0);\n"
    "  if (swapped != 0) t = t.bgra;\n"
    "  uvec4 c = uvec4(t * 255.0 + 0.5);\n"
    "  if (c.a == 0u) { color = vec4(0.0); return; }\n"
    "  float alpha = float(c.a) / 255.0;\n"
    "  vec3 rgb;\n"
    "  for (int i = 0; i < 3; i++) {\n"
    "    uint s = c.a == 255u ? c[i] : (c[i] * 255u + c.a / 2u) / c.a;\n"
    "    rgb[i] = texelFetch(decodeTable, ivec2(int(min(s, 255u)), 0), 0).r * alpha;\n"
    "  }\n"
    "  color = vec4(rgb, alpha);\n"
    "}\n";

// blur-agx2: a level of the chain from the one above it, thirteen bilinear taps
static const char *downsampleSource = FRAGMENT_PROLOGUE
    "uniform sampler2D source;\n"
    "uniform vec2 size;\n"
    "const vec3 taps[13] = vec3[13](\n"
    "  vec3(1.0, -1.0, 0.07708740234375), vec3(-1.0, -1.0, 0.07708740234375), vec3(-1.0, 1.0, 0.07708740234375),\n"
    "  vec3(1.0, 1.0, 0.07708740234375), vec3(0.0, 0.0, 0.10546875), vec3(-1.0, 0.0, 0.0902099609375),\n"
    "  vec3(0.0, -1.0, 0.0902099609375), vec3(1.0, 0.0, 0.0902099609375), vec3(0.0, 1.0, 0.0902099609375),\n"
    "  vec3(-2.0, 0.0, 0.05633544921875), vec3(0.0, -2.0, 0.05633544921875), vec3(2.0, 0.0, 0.05633544921875),\n"
    "  vec3(0.0, 2.0, 0.05633544921875));\n"
    "void main() {\n"
    "  vec4 sum = vec4(0.0);\n"
    "  for (int t = 0; t < 13; t++)\n"
    "    sum += textureLod(source, (gl_FragCoord.xy + taps[t].xy) / size, 0.0) * taps[t].z;\n"
    "  color = sum;\n"
    "}\n";

// sdf-probe, sdf-union and background-all: the material's colour over the backdrop where the glass and its shadow are,
// the backdrop's own bytes elsewhere
static const char *shadeSource = FRAGMENT_PROLOGUE
    "uniform uvec4 M[20];\n"
    "uniform uvec4 X[2];\n"
    "uniform sampler2D pyramid;\n"
    "uniform sampler2D backdrop;\n"
    "uniform sampler2D shapes;\n"
    "uniform sampler2D encodeTable;\n"
    "uniform int shapeCount;\n"
    "uniform int swapped;\n"
    "uniform float unionSmoothness;\n"
    "uniform vec2 size;\n"
    "uniform float maxLod;\n"
    "uniform ivec4 region;\n"
    "float U(int o) { int w = o >> 2; return uintBitsToFloat(M[w >> 2][w & 3]); }\n"
    "uint Wd(int o) { int w = o >> 2; return M[w >> 2][w & 3]; }\n"
    "float E(int o) { int w = o >> 2; return uintBitsToFloat(X[w >> 2][w & 3]); }\n"
    "bool flagAt(int o) { int w = o >> 2; return ((X[w >> 2][w & 3] >> uint(8 * (o & 3))) & 255u) != 0u; }\n"
    "vec4 H4(int o) { return vec4(unpackHalf2x16(Wd(o)), unpackHalf2x16(Wd(o + 4))); }\n"
    "float sat(float v) { return clamp(v, 0.0, 1.0); }\n"
    "float h(float x) {\n"
    "  if (isnan(x) || isinf(x) || abs(x) >= 65520.0) return x;\n"
    "  uint bits = floatBitsToUint(x);\n"
    "  uint sgn = (bits >> 16) & 0x8000u;\n"
    "  int exponent = int((bits >> 23) & 0xffu) - 127;\n"
    "  if (exponent < -25) return unpackHalf2x16(sgn).x;\n"
    "  uint significand = (bits & 0x7fffffu) | 0x800000u;\n"
    "  int shift = 13 + max(-14 - exponent, 0);\n"
    "  uint retained = significand >> uint(shift);\n"
    "  uint rnd = (1u << uint(shift - 1)) - 1u + (retained & 1u);\n"
    "  uint rounded = (significand + rnd) >> uint(shift);\n"
    "  uint encoded = uint(max(exponent + 14, 0)) * 1024u + rounded;\n"
    "  return unpackHalf2x16(sgn | encoded).x;\n"
    "}\n"
    "struct Sdf { float r; vec2 g; float a; };\n"
    "vec3 supercircle(float px, float py, float ex, float ey, float radius, float bx, float by) {\n"
    "  float r = abs(radius), scaled = r * 1.5286649465560913;\n"
    "  float reach = mix(scaled, r, max(bx, by));\n"
    "  float qx = px - ex + reach, qy = py - ey + reach;\n"
    "  float zx = abs(max(0.0, (px - ex + scaled) / scaled)), zy = abs(max(0.0, (py - ey + scaled) / scaled));\n"
    "  float len = sqrt(zx * zx + zy * zy), hi = max(zx, zy), lo = min(zx, zy);\n"
    "  float t = hi == 0.0 ? 0.0 : clamp(lo / hi, 0.0, 1.0);\n"
    "  float poly = ((((3.1560099124908447 - t * 0.9260540008544922) * t - 3.6412200927734375) * t + 1.268030047416687) * t +\n"
    "               0.2685309946537018);\n"
    "  float curve = len + 1.0 - 1.0 / (1.0 - t * t * clamp(len, 0.0, 1.0) * poly);\n"
    "  float rx = max(0.0, zx * 1.5286649465560913 - 0.5286650061607361), ry = max(0.0, zy * 1.5286649465560913 - 0.5286650061607361);\n"
    "  float circle = sqrt(rx * rx + ry * ry) * 0.6541655659675598 + 0.3458344340324402;\n"
    "  float direction = zy > zx ? 1.0 : -1.0;\n"
    "  float w = clamp(0.5 - direction + direction * t, 0.0, 1.0);\n"
    "  float d = scaled * h(mix(mix(curve, circle, bx), mix(curve, circle, by), w) - 1.0);\n"
    "  float ppx = max(0.0, qx), ppy = max(0.0, qy), dt = ppx * ppx + ppy * ppy;\n"
    "  vec3 o;\n"
    "  o.x = min(max(qx, qy), 0.0) + d;\n"
    "  if (dt > 0.0) { float inv = 1.0 / sqrt(dt); o.y = ppx * inv; o.z = ppy * inv; }\n"
    "  else { o.y = qx > qy ? 1.0 : 0.0; o.z = qx > qy ? 0.0 : 1.0; }\n"
    "  return o;\n"
    "}\n"
    "Sdf computeSdf(int k, float u, float v) {\n"
    "  vec4 a = texelFetch(shapes, ivec2(k * 5, 0), 0), m = texelFetch(shapes, ivec2(k * 5 + 1, 0), 0);\n"
    "  vec4 b = texelFetch(shapes, ivec2(k * 5 + 2, 0), 0), t0 = texelFetch(shapes, ivec2(k * 5 + 3, 0), 0);\n"
    "  vec4 t1 = texelFetch(shapes, ivec2(k * 5 + 4, 0), 0);\n"
    "  float px = t0.x * u + t0.y * v + t0.z, py = t1.x * u + t1.y * v + t1.z;\n"
    "  float sx = px >= 0.0 ? 1.0 : -1.0, sy = py >= 0.0 ? 1.0 : -1.0;\n"
    "  int mode = int(abs(a.z));\n"
    "  vec3 res;\n"
    "  if (mode < 4) {\n"
    "    float qx = abs(px) - a.x, qy = abs(py) - a.y;\n"
    "    res = vec3(max(qx, qy), (qx > qy ? 1.0 : 0.0) * sx, (qx > qy ? 0.0 : 1.0) * sy);\n"
    "  } else if (mode == 4) {\n"
    "    res = supercircle(abs(px), abs(py), a.x, a.y, b.z, b.x, b.y);\n"
    "    res.y *= sx;\n"
    "    res.z *= sy;\n"
    "  } else {\n"
    "    vec4 avg = vec4((b.x + b.y) * 0.5, (b.x + b.w) * 0.5, (b.w + b.z) * 0.5, (b.y + b.z) * 0.5);\n"
    "    vec4 extent = vec4(a.x, a.y, a.x, a.y), weight;\n"
    "    for (int i = 0; i < 4; i++) {\n"
    "      float wv = clamp((-1.5286649465560913 - extent[i] / avg[i]) * -1.891557216644287, 0.0, 1.0);\n"
    "      weight[i] = avg[i] < 0.0 ? wv : 1.0;\n"
    "    }\n"
    "    res = supercircle(px, py, a.x, a.y, b.y, weight.x, weight.w);\n"
    "    vec3 n = supercircle(-px, py, a.x, a.y, b.x, weight.x, weight.y);\n"
    "    n.y = -n.y;\n"
    "    if (n.x > res.x) res = n;\n"
    "    n = supercircle(px, -py, a.x, a.y, b.z, weight.z, weight.w);\n"
    "    n.z = -n.z;\n"
    "    if (n.x > res.x) res = n;\n"
    "    n = supercircle(-px, -py, a.x, a.y, b.w, weight.z, weight.y);\n"
    "    n.y = -n.y;\n"
    "    n.z = -n.z;\n"
    "    if (n.x > res.x) res = n;\n"
    "  }\n"
    "  float nx = res.y, ny = res.z;\n"
    "  if (a.w != 0.0) {\n"
    "    float rx = px, ry = a.x * py / a.y, l = sqrt(rx * rx + ry * ry);\n"
    "    if (l > 0.0) { rx /= l; ry /= l; }\n"
    "    nx = mix(nx, rx, a.w);\n"
    "    ny = mix(ny, ry, a.w);\n"
    "  }\n"
    "  float l = sqrt(nx * nx + ny * ny);\n"
    "  if (l > 0.0) { nx /= l; ny /= l; }\n"
    "  return Sdf(res.x, vec2(nx * m.x + ny * m.y, nx * m.z + ny * m.w), 1.0);\n"
    "}\n"
    "Sdf sdfUnion(Sdf a, Sdf b, float k0) {\n"
    "  if (b.a == 0.0) { b.r = 10000.0; b.g = vec2(0.0); }\n"
    "  float k = sat(0.5 - 0.5 * (a.g.x * b.g.x + a.g.y * b.g.y)) * k0;\n"
    "  if (k == 0.0 && a.r == b.r) return Sdf(a.r, a.g, 1.0);\n"
    "  float hv = sat(0.5 + 0.5 * (b.r - a.r) / k);\n"
    "  return Sdf(mix(b.r, a.r, hv) - k * hv * (1.0 - hv), mix(b.g, a.g, hv), 1.0);\n"
    "}\n"
    "Sdf sdfAt(float u, float v) {\n"
    "  Sdf acc = computeSdf(0, u, v);\n"
    "  for (int i = 1; i < shapeCount; i++) acc = sdfUnion(acc, computeSdf(i, u, v), unionSmoothness);\n"
    "  return acc;\n"
    "}\n"
    "float shadowProfile(float d) {\n"
    "  float x = h(sat(h(h(h(d) * 0.25) + 0.5)));\n"
    "  x = h(h(x * 4.0) - 2.0);\n"
    "  float x2 = h(x * x);\n"
    "  float q = h(0.0029544830322265625 * x2 - 0.034454345703125);\n"
    "  q = h(q * x2 + 0.168212890625);\n"
    "  q = h(q * x2 - 0.560546875);\n"
    "  return h(q * x + 0.5);\n"
    "}\n"
    "float displacement(float distance, float amount, float invHeight) {\n"
    "  float t = sat(-distance * invHeight);\n"
    "  return amount - amount * sat(sqrt((2.0 - t) * t));\n"
    "}\n"
    "float lodForRadius(float radius) { return max(0.0, log2(radius < 2.0 ? radius * 0.5 + 1.0 : radius)); }\n"
    "float lodForDistance(float distance) {\n"
    "  vec3 a = vec3(U(176), U(180), U(184)), b = vec3(U(180), U(184), U(188)), t;\n"
    "  for (int i = 0; i < 3; i++) {\n"
    "    float range = b[i] - a[i];\n"
    "    t[i] = range == 0.0 ? 0.0 : sat(distance * (1.0 / range) + -a[i] / range);\n"
    "  }\n"
    "  return lodForRadius((U(160) - (U(164) * t.x + U(168) * t.y + U(172) * t.z)) * U(40));\n"
    "}\n"
    "vec4 sampleLod(float u, float v, float lod) {\n"
    "  return textureLod(pyramid, vec2(u, v), lod > 0.0 ? min(lod, maxLod) : 0.0);\n"
    "}\n"
    "vec3 zeroTiny(vec3 c) { return mix(c, vec3(0.0), lessThan(abs(c), vec3(0.000001))); }\n"
    "vec4 cleanSample(float u, float v, float lod) { vec4 c = sampleLod(u, v, lod); return vec4(zeroTiny(c.rgb), c.a); }\n"
    "vec3 straight(vec4 c) { return zeroTiny(c.rgb / max(c.a, 0.000001)); }\n"
    "vec3 unpremultipliedSample(float u, float v, float radius) { return straight(sampleLod(u, v, lodForRadius(radius))); }\n"
    "vec4 fourTap(float u, float v, float lod) {\n"
    "  float ox = lod * 0.25 / size.x, oy = lod * 0.25 / size.y;\n"
    "  vec4 o = sampleLod(u + ox, v + oy, lod) * 0.25;\n"
    "  o += sampleLod(u + ox, v - oy, lod) * 0.25;\n"
    "  o += sampleLod(u - ox, v + oy, lod) * 0.25;\n"
    "  o += sampleLod(u - ox, v - oy, lod) * 0.25;\n"
    "  return vec4(zeroTiny(o.rgb), o.a);\n"
    "}\n"
    "vec4 aberrate(float u, float v, float ox, float oy, float lod) {\n"
    "  vec4 sum = vec4(0.0), c;\n"
    "  float t = 1.0;\n"
    "  for (int i = 0; i < 3; i++) {\n"
    "    c = fourTap(u + t * ox, v + t * oy, lod);\n"
    "    float a = max(c.a, 0.000001);\n"
    "    sum.r += c.r / a * t;\n"
    "    sum.g += c.g / a * (1.0 - t);\n"
    "    sum.a += c.a;\n"
    "    t -= 0.3333333432674408;\n"
    "  }\n"
    "  t = 0.0;\n"
    "  for (int i = 0; i < 4; i++) {\n"
    "    c = fourTap(u - t * ox, v - t * oy, lod);\n"
    "    float a = max(c.a, 0.000001);\n"
    "    sum.g += c.g / a * (1.0 - t);\n"
    "    sum.b += c.b / a * t;\n"
    "    sum.a += c.a;\n"
    "    t += 0.3333333432674408;\n"
    "  }\n"
    "  float alpha = sum.a * 0.1428571492433548;\n"
    "  return vec4(sum.r * 0.5 * alpha, sum.g * 0.3333333432674408 * alpha, sum.b * 0.5, alpha * alpha);\n"
    "}\n"
    "vec3 applyMatrix(int o, vec3 c) {\n"
    "  vec4 r = H4(o), g = H4(o + 8), b = H4(o + 16);\n"
    "  return vec3(c.r * r.x + c.g * r.y + c.b * r.z + r.w, c.r * g.x + c.g * g.y + c.b * g.z + g.w, c.r * b.x + c.g * b.y + c.b * b.z + b.w);\n"
    "}\n"
    "vec3 saturationClip(vec3 c) {\n"
    "  float luma = c.r * 0.2125999927520752 + c.g * 0.7152000069618225 + c.b * 0.0722000002861023;\n"
    "  float k = sat(1.0 - luma * E(16)), w = 1.0 + (1.0 - k) * 0.30000001192092896;\n"
    "  return mix(vec3(k * luma), k * c, w);\n"
    "}\n"
    "vec3 mappedFace(vec3 c) { return applyMatrix(80, E(16) > 0.0 ? saturationClip(c) : c); }\n"
    "float highlight(Sdf s, float width, float coverage) {\n"
    "  float height = U(272), d = s.r + U(284);\n"
    "  bool stroke = flagAt(22);\n"
    "  if (height <= 0.0 || d >= width * 0.5 || (stroke ? coverage >= 1.0 : height + width * 0.5 <= -d) || s.a == 0.0) return 0.0;\n"
    "  float profile = 1.0;\n"
    "  if (!stroke) { float ramp = 1.0 - sat(-d / height); profile = mix(ramp != 0.0 ? 1.0 : 0.0, ramp, 0.75); }\n"
    "  float inner = stroke ? 1.0 - coverage : sat((d + height) / width + 0.5);\n"
    "  float mask = profile * s.a * inner * sat(-d / width + 0.5);\n"
    "  float angle = U(264) * s.g.x + U(268) * s.g.y;\n"
    "  float spread = U(276), denom = max(1.0 - spread, 0.000001);\n"
    "  vec2 lobes = vec2(clamp((angle - spread) / denom, 0.0, 1.0), clamp((-angle - spread) / denom, 0.0, 1.0)) * mask;\n"
    "  lobes /= max(1.0 + U(280) * (1.0 - lobes), vec2(0.000001));\n"
    "  return lobes.x + lobes.y;\n"
    "}\n"
    "float ringShadow(float u, float v, float coverage) {\n"
    "  if (U(256) <= 0.0 || (coverage <= 0.0 && U(260) >= 1.0)) return 0.0;\n"
    "  Sdf shifted = sdfAt(u + U(240), v + U(244));\n"
    "  float invRadius = 1.0 / max(U(252), 0.000001);\n"
    "  float a = shifted.r * invRadius, b = a + U(248) * invRadius;\n"
    "  float ring = h(sat(h(shadowProfile(a * 0.707099974155426) - shadowProfile(b * 0.707099974155426))));\n"
    "  return U(256) * shifted.a * ring * mix(1.0, coverage, U(260));\n"
    "}\n"
    "bool shade(float u, float v, Sdf s, float width, out vec4 result) {\n"
    "  result = vec4(0.0);\n"
    "  float coverage = sat(0.5 - s.r / width) * s.a;\n"
    "  float gu = s.g.x * U(0) + s.g.y * U(4), gv = s.g.x * U(8) + s.g.y * U(12);\n"
    "  float light = highlight(s, width, coverage);\n"
    "  float ring = ringShadow(u, v, coverage);\n"
    "  vec4 shadow = vec4(0.0);\n"
    "  if (coverage < 1.0) {\n"
    "    Sdf shifted = sdfAt(u + U(64), v + U(68));\n"
    "    float strength = U(220) * shifted.a * shadowProfile(U(76) * shifted.r);\n"
    "    if (coverage == 0.0 && strength < 0.000001 && light < 0.000001 && ring < 0.000001) return false;\n"
    "    vec4 r = H4(128), g = H4(136), b = H4(144);\n"
    "    vec3 c = vec3(r.w, g.w, b.w);\n"
    "    float alpha = U(156);\n"
    "    if (U(152) > 0.000001) {\n"
    "      float offset = displacement(s.r + U(216), U(56), U(60));\n"
    "      vec3 rgb = unpremultipliedSample(u + offset * gu, v + offset * gv, U(72));\n"
    "      c.r += U(152) * (rgb.r * r.x + rgb.g * r.y + rgb.b * r.z);\n"
    "      c.g += U(152) * (rgb.r * g.x + rgb.g * g.y + rgb.b * g.z);\n"
    "      c.b += U(152) * (rgb.r * b.x + rgb.g * b.y + rgb.b * b.z);\n"
    "      alpha = mix(alpha, 1.0, U(152));\n"
    "    }\n"
    "    shadow = vec4(c * strength, alpha * strength);\n"
    "  }\n"
    "  vec4 face = vec4(0.0);\n"
    "  if (coverage > 0.0) {\n"
    "    float inner = displacement(s.r, U(16), U(20));\n"
    "    float su = u + inner * gu, sv = v + inner * gv, lod = lodForDistance(s.r + inner);\n"
    "    vec4 smp = cleanSample(su, sv, lod);\n"
    "    if (U(308) != 0.0) {\n"
    "      float dx = U(312), dy = U(316), a0 = U(0), a1 = U(4), b0 = U(8), b1 = U(12);\n"
    "      vec2 row0 = vec2(a0 * dx + a1 * dy, dx * a1 - dy * a0), row1 = vec2(b0 * dx + b1 * dy, dx * b1 - dy * b0);\n"
    "      float ox = row1.x * s.g.x + row1.y * s.g.y, oy = row0.x * s.g.x + row0.y * s.g.y;\n"
    "      float t = sat((-s.r - E(4)) * E(0)), k = U(308) * (1.0 - sat(sqrt((2.0 - t) * t)));\n"
    "      smp = aberrate(su, sv, ox * k, oy * k, lod);\n"
    "    }\n"
    "    vec3 innerRGB = smp.rgb / max(smp.a, 0.000001);\n"
    "    if (flagAt(21)) {\n"
    "      float fillLod = lodForRadius(U(292)), ox = fillLod * 0.25 / size.x, oy = fillLod * 0.25 / size.y;\n"
    "      vec3 fill = straight(0.5 * (sampleLod(u + ox, v + oy, fillLod) + sampleLod(u - ox, v - oy, fillLod)));\n"
    "      vec3 combined = U(300) * min(innerRGB, fill) + U(296) * max(innerRGB, fill) + (1.0 - U(300) - U(296)) * innerRGB;\n"
    "      innerRGB = mix(combined, fill, U(304));\n"
    "    }\n"
    "    face = vec4(innerRGB, 1.0);\n"
    "    if (U(224) > 0.0) {\n"
    "      float outer = displacement(s.r, U(24), U(28)), span = U(36) - U(32);\n"
    "      vec4 outerColor = cleanSample(u + outer * gu, v + outer * gv, lodForDistance(s.r + outer));\n"
    "      face = mix(face, outerColor, sat(s.r * (1.0 / span) + -U(32) / span) * U(224));\n"
    "    }\n"
    "    if (U(204) > 0.0) {\n"
    "      vec3 rgb = face.rgb;\n"
    "      face.rgb = mix(rgb, applyMatrix(80, E(16) > 0.0 ? saturationClip(rgb) : rgb), U(204));\n"
    "    }\n"
    "    float offset = displacement(s.r, U(48), U(52));\n"
    "    vec3 mappedBleed = applyMatrix(104, unpremultipliedSample(u + offset * gu, v + offset * gv, U(44)));\n"
    "    float span = U(196) - U(192);\n"
    "    float ramp = sat(s.r * (1.0 / span) + -U(192) / span);\n"
    "    float luma = sat(face.r * 0.21250000596046448 + face.g * 0.7153999805450439 + face.b * 0.07209999859333038);\n"
    "    float darken = U(208) * luma + U(212);\n"
    "    float weight = darken * darken * ramp;\n"
    "    weight = weight * weight * U(200);\n"
    "    face.rgb = mix(face.rgb, mappedBleed, weight);\n"
    "  }\n"
    "  vec4 c = mix(shadow, face, coverage);\n"
    "  c.rgb *= 1.0 - ring;\n"
    "  c.a = c.a * (1.0 - ring) + ring;\n"
    "  if (light > 0.000001) {\n"
    "    vec3 original = vec3(0.0), combined = c.rgb;\n"
    "    float remaining = 1.0 - c.a;\n"
    "    if (c.a < 1.0) {\n"
    "      original = straight(sampleLod(u, v, 0.0));\n"
    "      vec3 adjusted = original;\n"
    "      if (U(204) > 0.0) {\n"
    "        vec3 mapped = mappedFace(original);\n"
    "        if (flagAt(24)) mapped = U(288) < 0.0 ? min(mapped, original) : max(mapped, original);\n"
    "        adjusted = mix(original, mapped, U(204) * light);\n"
    "      }\n"
    "      combined += remaining * adjusted;\n"
    "    }\n"
    "    combined *= 1.0 + U(288) * light * (3.0 - 2.0 * combined);\n"
    "    float alpha = c.a + remaining * light * (flagAt(23) ? 1.0 : 0.0);\n"
    "    c = vec4(combined - (1.0 - alpha) * original, alpha);\n"
    "  }\n"
    "  if (U(228) > 0.0) {\n"
    "    float weight = (1.0 - sat((s.r - U(232)) * U(236))) * U(228);\n"
    "    float alpha = sat(c.a), a = max(c.a, 0.000001);\n"
    "    c.rgb = mix(c.rgb, E(8) * c.rgb * alpha / a, weight);\n"
    "    c.a = mix(c.a, alpha, weight);\n"
    "  }\n"
    "  if (E(12) > 0.0) {\n"
    "    float a = max(c.a, 0.000001);\n"
    "    vec3 rgb = c.rgb / a;\n"
    "    if (flagAt(20)) {\n"
    "      float peak = max(rgb.r, max(rgb.g, rgb.b));\n"
    "      if (peak > E(12)) rgb *= E(12) / peak;\n"
    "    } else {\n"
    "      rgb = clamp(rgb, -0.75, E(12));\n"
    "    }\n"
    "    c.rgb = rgb * c.a;\n"
    "  }\n"
    "  result = c;\n"
    "  return true;\n"
    "}\n"
    "float encodeByte(float linear) {\n"
    "  int i = int(clamp(linear, 0.0, 1.0) * 8191.0 + 0.5);\n"
    "  return texelFetch(encodeTable, ivec2(i & 127, i >> 7), 0).r;\n"
    "}\n"
    "vec4 pack(vec4 c) {\n"
    "  float alpha = sat(c.a), a = roundEven(alpha * 255.0);\n"
    "  if (a == 0.0) return vec4(0.0);\n"
    "  uint au = uint(a);\n"
    "  vec3 o;\n"
    "  for (int i = 0; i < 3; i++) o[i] = float((uint(encodeByte(c[i] / alpha)) * au + 127u) / 255u);\n"
    "  return vec4(o, a) / 255.0;\n"
    "}\n"
    "void main() {\n"
    "  float u = gl_FragCoord.x / size.x, v = gl_FragCoord.y / size.y;\n"
    "  Sdf s = sdfAt(u, v);\n"
    "  float width = max(abs(dFdx(s.r)) + abs(dFdy(s.r)), 0.0001);\n"
    "  ivec2 p = ivec2(gl_FragCoord.xy);\n"
    "  vec4 original = texelFetch(backdrop, p, 0);\n"
    "  if (swapped != 0) original = original.bgra;\n"
    "  vec4 glass;\n"
    "  if (p.x < region.x || p.y < region.y || p.x >= region.z || p.y >= region.w || !shade(u, v, s, width, glass)) {\n"
    "    color = original;\n"
    "    return;\n"
    "  }\n"
    "  color = pack(glass + texelFetch(pyramid, p, 0) * (1.0 - sat(glass.a)));\n"
    "}\n";

// PDGlassBlendLayers: each pixel from the layers of the shapes nearest it
static const char *blendSource = FRAGMENT_PROLOGUE
    "uniform sampler2D layer0, layer1, layer2, layer3, layer4, layer5, layer6, layer7;\n"
    "uniform sampler2D shapes;\n"
    "uniform int shapeCount;\n"
    "uniform int layerCount;\n"
    "uniform float scale;\n"
    "uniform float falloff;\n"
    "vec4 layerAt(int l, ivec2 p) {\n"
    "  if (l == 0) return texelFetch(layer0, p, 0);\n"
    "  if (l == 1) return texelFetch(layer1, p, 0);\n"
    "  if (l == 2) return texelFetch(layer2, p, 0);\n"
    "  if (l == 3) return texelFetch(layer3, p, 0);\n"
    "  if (l == 4) return texelFetch(layer4, p, 0);\n"
    "  if (l == 5) return texelFetch(layer5, p, 0);\n"
    "  if (l == 6) return texelFetch(layer6, p, 0);\n"
    "  return texelFetch(layer7, p, 0);\n"
    "}\n"
    "float distanceTo(int k, float x, float y) {\n"
    "  vec4 rect = texelFetch(shapes, ivec2(2 * k, 1), 0);\n"
    "  float hw = rect.z / 2.0, hh = rect.w / 2.0;\n"
    "  float r = min(max(texelFetch(shapes, ivec2(2 * k + 1, 1), 0).x, 0.0), min(hw, hh));\n"
    "  float qx = abs(x - (rect.x + hw)) - hw + r, qy = abs(y - (rect.y + hh)) - hh + r;\n"
    "  return min(max(qx, qy), 0.0) + length(vec2(max(qx, 0.0), max(qy, 0.0))) - r;\n"
    "}\n"
    "void main() {\n"
    "  ivec2 p = ivec2(gl_FragCoord.xy);\n"
    "  float x = gl_FragCoord.x / scale, y = gl_FragCoord.y / scale, nearest = 1e30, total = 0.0;\n"
    "  float weight[8] = float[8](0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0);\n"
    "  for (int k = 0; k < shapeCount; k++) nearest = min(nearest, distanceTo(k, x, y));\n"
    "  for (int k = 0; k < shapeCount; k++) {\n"
    "    int l = int(texelFetch(shapes, ivec2(2 * k + 1, 1), 0).y);\n"
    "    weight[l] += exp(-(distanceTo(k, x, y) - nearest) / falloff);\n"
    "  }\n"
    "  for (int l = 0; l < layerCount; l++) total += weight[l];\n"
    "  vec4 channel = vec4(0.0);\n"
    "  for (int l = 0; l < layerCount; l++) channel += weight[l] / total * floor(layerAt(l, p) * 255.0 + 0.5);\n"
    "  color = clamp(floor(channel + 0.5), 0.0, 255.0) / 255.0;\n"
    "}\n";

#define REFLECT_SOURCE                                                                                                         \
    "uniform ivec4 contentOrigin;\n"                                                                                         \
    "uniform ivec4 contentSize;\n"                                                                                           \
    "int reflectIndex(int v, int n) {\n"                                                                                     \
    "  if (n <= 1) return 0;\n"                                                                                              \
    "  int period = 2 * n;\n"                                                                                                \
    "  v = v >= 0 ? v % period : period - 1 - (-v - 1) % period;\n"                                                         \
    "  return v < n ? v : period - 1 - v;\n"                                                                                 \
    "}\n"                                                                                                                    \
    "ivec2 mirror(ivec2 p) {\n"                                                                                              \
    "  return ivec2(reflectIndex(p.x - contentOrigin.x, contentSize.x), reflectIndex(p.y - contentOrigin.y, contentSize.y));\n" \
    "}\n"

// one box pass of a background extension's blur over the box it is worked out in, clamped at the box's edges; the first
// reads the content through its reflection. The sums are of bytes, rounded as NSBackgroundExtensionView rounds them
static const char *extensionBoxSource = FRAGMENT_PROLOGUE
    "uniform sampler2D source;\n"
    "uniform int mirrored;\n"
    "uniform int horizontal;\n"
    "uniform int radius;\n"
    "uniform ivec4 origin;\n"
    "uniform ivec4 boxSize;\n"
    REFLECT_SOURCE
    "void main() {\n"
    "  ivec2 p = ivec2(gl_FragCoord.xy);\n"
    "  uvec4 sum = uvec4(0u);\n"
    "  for (int k = -radius; k <= radius; k++) {\n"
    "    ivec2 q = horizontal != 0 ? ivec2(clamp(p.x + k, 0, boxSize.x - 1), p.y) : ivec2(p.x, clamp(p.y + k, 0, boxSize.y - 1));\n"
    "    if (mirrored != 0) q = mirror(q + origin.xy);\n"
    "    sum += uvec4(texelFetch(source, q, 0) * 255.0 + 0.5);\n"
    "  }\n"
    "  uint span = uint(2 * radius + 1);\n"
    "  color = vec4((sum + span / 2u) / span) / 255.0;\n"
    "}\n";

// the strip: the reflected content, sharp at the content's edge and the blurred copy further out
static const char *extensionMixSource = FRAGMENT_PROLOGUE
    "uniform sampler2D content;\n"
    "uniform sampler2D blurred;\n"
    "uniform ivec4 origin;\n"
    "uniform float ramp;\n"
    REFLECT_SOURCE
    "void main() {\n"
    "  ivec2 p = ivec2(gl_FragCoord.xy), q = p + origin.xy;\n"
    "  vec4 a = floor(texelFetch(content, mirror(q), 0) * 255.0 + 0.5), b = floor(texelFetch(blurred, p, 0) * 255.0 + 0.5);\n"
    "  float dx = max(max(float(contentOrigin.x - q.x), 0.0), float(q.x - (contentOrigin.x + contentSize.x - 1)));\n"
    "  float dy = max(max(float(contentOrigin.y - q.y), 0.0), float(q.y - (contentOrigin.y + contentSize.y - 1)));\n"
    "  float t = min(sqrt(dx * dx + dy * dy) / ramp, 1.0);\n"
    "  color = roundEven(a + (b - a) * (t * t * (3.0 - 2.0 * t))) / 255.0;\n"
    "}\n";

static struct {
    unsigned generation;
    bool broken;
    unsigned decode, downsample, shade, blend, extensionBox, extensionMix;
    struct { int backdrop, table, swapped; } decodeUniforms;
    struct { int source, size; } downsampleUniforms;
    struct {
        int material[20], extension[2];
        int pyramid, backdrop, shapes, encode, shapeCount, swapped, smoothness, size, maxLod, region;
    } shadeUniforms;
    struct { int layers[MAX_LAYERS], shapes, shapeCount, layerCount, scale, falloff; } blendUniforms;
    struct { int source, mirrored, horizontal, radius, origin, boxSize, contentOrigin, contentSize; } boxUniforms;
    struct { int content, blurred, origin, ramp, contentOrigin, contentSize; } mixUniforms;
    unsigned framebuffer;
    unsigned decodeTable, encodeTable;
    unsigned backdrop;
    int backdropWidth, backdropHeight;
    unsigned pyramid, pyramidFormat, pyramidType;
    int pyramidWidth, pyramidHeight, pyramidLevels;
    unsigned shapes;
    int shapesWidth;
    unsigned outputs[MAX_LAYERS + 1];
    int outputWidth[MAX_LAYERS + 1], outputHeight[MAX_LAYERS + 1];
    unsigned strips[3];
    int stripWidth[3], stripHeight[3];
    int maxTextureSize;
} gpu;

static bool disabled(void)
{
    static int value = -1;

    if (value < 0)
        value = getenv("PD_GLASS_CPU") != NULL;
    return value != 0;
}

bool PDGlassGPUAvailable(void)
{
    return O2GLESDeviceShared() != NULL && !disabled() && !gpu.broken;
}

// the names of the context a GPU reset took away: forgotten, not deleted
static void forget(unsigned generation)
{
    memset(&gpu, 0, sizeof gpu);
    gpu.generation = generation;
}

static unsigned compileShader(const struct O2GLESFunctions *gl, unsigned type, const char *source)
{
    unsigned shader = gl->CreateShader(type);
    int status = 0;

    if (shader == 0)
        return 0;
    gl->ShaderSource(shader, 1, &source, NULL);
    gl->CompileShader(shader);
    gl->GetShaderiv(shader, O2GL_COMPILE_STATUS, &status);
    if (!status) {
        if (getenv("PD_GLASS_TRACE") != NULL) {
            char log[4096];
            int length = 0;

            gl->GetShaderInfoLog(shader, (int)sizeof log, &length, log);
            fprintf(stderr, "PDGlass: a shader does not compile: %.*s\n", length, log);
        }
        gl->DeleteShader(shader);
        return 0;
    }
    return shader;
}

static unsigned linkProgram(const struct O2GLESFunctions *gl, const char *fragment)
{
    unsigned vs = compileShader(gl, O2GL_VERTEX_SHADER, vertexSource), fs = vs != 0 ? compileShader(gl, O2GL_FRAGMENT_SHADER, fragment) : 0;
    unsigned program = 0;
    int status = 0;

    if (fs != 0 && (program = gl->CreateProgram()) != 0) {
        gl->AttachShader(program, vs);
        gl->AttachShader(program, fs);
        gl->LinkProgram(program);
        gl->GetProgramiv(program, O2GL_LINK_STATUS, &status);
        if (!status) {
            if (getenv("PD_GLASS_TRACE") != NULL) {
                char log[4096];
                int length = 0;

                gl->GetProgramInfoLog(program, (int)sizeof log, &length, log);
                fprintf(stderr, "PDGlass: a program does not link: %.*s\n", length, log);
            }
            program = 0;
        }
    }
    if (vs != 0)
        gl->DeleteShader(vs);
    if (fs != 0)
        gl->DeleteShader(fs);
    return program;
}

static unsigned newTexture(const struct O2GLESFunctions *gl, int width, int height, unsigned internal, unsigned format,
                           unsigned type, const void *pixels, unsigned filter)
{
    unsigned name = 0;

    gl->GenTextures(1, &name);
    gl->BindTexture(O2GL_TEXTURE_2D, name);
    gl->TexParameteri(O2GL_TEXTURE_2D, O2GL_TEXTURE_MIN_FILTER, (int)filter);
    gl->TexParameteri(O2GL_TEXTURE_2D, O2GL_TEXTURE_MAG_FILTER, filter == GL_LINEAR_MIPMAP_LINEAR ? GL_LINEAR : (int)filter);
    gl->TexParameteri(O2GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
    gl->TexParameteri(O2GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
    gl->TexImage2D(O2GL_TEXTURE_2D, 0, (int)internal, width, height, 0, format, type, pixels);
    return name;
}

// a texture of exactly this size, the one there was when it already is
static unsigned sizedTexture(const struct O2GLESFunctions *gl, unsigned *name, int *w, int *h, int width, int height,
                             unsigned internal, unsigned format, unsigned type, unsigned filter)
{
    if (*name != 0 && *w == width && *h == height)
        return *name;
    if (*name != 0)
        gl->DeleteTextures(1, name);
    *name = newTexture(gl, width, height, internal, format, type, NULL, filter);
    *w = width;
    *h = height;
    return *name;
}

// the software renderer's sRGB tables: 256 decoded bytes, and the byte for each of 8192 linear steps
static bool buildTables(const struct O2GLESFunctions *gl)
{
    float decode[256], *encode = malloc(8192 * sizeof(float));

    if (encode == NULL)
        return false;
    for (int i = 0; i < 256; i++) {
        float c = i / 255.0f;

        decode[i] = c <= 0.04045f ? c / 12.92f : powf((c + 0.055f) / 1.055f, 2.4f);
    }
    for (int i = 0; i < 8192; i++) {
        float c = i / 8191.0f, s = c <= 0.0031308f ? c * 12.92f : 1.055f * powf(c, 1.0f / 2.4f) - 0.055f;

        encode[i] = (float)lrintf((s < 0 ? 0 : s > 1 ? 1 : s) * 255.0f);
    }
    gpu.decodeTable = newTexture(gl, 256, 1, GL_R32F, O2GL_RED, O2GL_FLOAT, decode, O2GL_NEAREST);
    gpu.encodeTable = newTexture(gl, 128, 64, GL_R32F, O2GL_RED, O2GL_FLOAT, encode, O2GL_NEAREST);
    free(encode);
    return gpu.decodeTable != 0 && gpu.encodeTable != 0;
}

static bool buildPrograms(const struct O2GLESFunctions *gl)
{
    char name[16];

    if ((gpu.decode = linkProgram(gl, decodeSource)) == 0 || (gpu.downsample = linkProgram(gl, downsampleSource)) == 0 ||
        (gpu.shade = linkProgram(gl, shadeSource)) == 0 || (gpu.blend = linkProgram(gl, blendSource)) == 0 ||
        (gpu.extensionBox = linkProgram(gl, extensionBoxSource)) == 0 || (gpu.extensionMix = linkProgram(gl, extensionMixSource)) == 0)
        return false;
    gpu.decodeUniforms.backdrop = gl->GetUniformLocation(gpu.decode, "backdrop");
    gpu.decodeUniforms.table = gl->GetUniformLocation(gpu.decode, "decodeTable");
    gpu.decodeUniforms.swapped = gl->GetUniformLocation(gpu.decode, "swapped");
    gpu.downsampleUniforms.source = gl->GetUniformLocation(gpu.downsample, "source");
    gpu.downsampleUniforms.size = gl->GetUniformLocation(gpu.downsample, "size");
    for (int i = 0; i < 20; i++) {
        snprintf(name, sizeof name, "M[%d]", i);
        gpu.shadeUniforms.material[i] = gl->GetUniformLocation(gpu.shade, name);
    }
    gpu.shadeUniforms.extension[0] = gl->GetUniformLocation(gpu.shade, "X[0]");
    gpu.shadeUniforms.extension[1] = gl->GetUniformLocation(gpu.shade, "X[1]");
    gpu.shadeUniforms.pyramid = gl->GetUniformLocation(gpu.shade, "pyramid");
    gpu.shadeUniforms.backdrop = gl->GetUniformLocation(gpu.shade, "backdrop");
    gpu.shadeUniforms.shapes = gl->GetUniformLocation(gpu.shade, "shapes");
    gpu.shadeUniforms.encode = gl->GetUniformLocation(gpu.shade, "encodeTable");
    gpu.shadeUniforms.shapeCount = gl->GetUniformLocation(gpu.shade, "shapeCount");
    gpu.shadeUniforms.swapped = gl->GetUniformLocation(gpu.shade, "swapped");
    gpu.shadeUniforms.smoothness = gl->GetUniformLocation(gpu.shade, "unionSmoothness");
    gpu.shadeUniforms.size = gl->GetUniformLocation(gpu.shade, "size");
    gpu.shadeUniforms.maxLod = gl->GetUniformLocation(gpu.shade, "maxLod");
    gpu.shadeUniforms.region = gl->GetUniformLocation(gpu.shade, "region");
    for (int i = 0; i < MAX_LAYERS; i++) {
        snprintf(name, sizeof name, "layer%d", i);
        gpu.blendUniforms.layers[i] = gl->GetUniformLocation(gpu.blend, name);
    }
    gpu.blendUniforms.shapes = gl->GetUniformLocation(gpu.blend, "shapes");
    gpu.blendUniforms.shapeCount = gl->GetUniformLocation(gpu.blend, "shapeCount");
    gpu.blendUniforms.layerCount = gl->GetUniformLocation(gpu.blend, "layerCount");
    gpu.blendUniforms.scale = gl->GetUniformLocation(gpu.blend, "scale");
    gpu.blendUniforms.falloff = gl->GetUniformLocation(gpu.blend, "falloff");
    gpu.boxUniforms.source = gl->GetUniformLocation(gpu.extensionBox, "source");
    gpu.boxUniforms.mirrored = gl->GetUniformLocation(gpu.extensionBox, "mirrored");
    gpu.boxUniforms.horizontal = gl->GetUniformLocation(gpu.extensionBox, "horizontal");
    gpu.boxUniforms.radius = gl->GetUniformLocation(gpu.extensionBox, "radius");
    gpu.boxUniforms.origin = gl->GetUniformLocation(gpu.extensionBox, "origin");
    gpu.boxUniforms.boxSize = gl->GetUniformLocation(gpu.extensionBox, "boxSize");
    gpu.boxUniforms.contentOrigin = gl->GetUniformLocation(gpu.extensionBox, "contentOrigin");
    gpu.boxUniforms.contentSize = gl->GetUniformLocation(gpu.extensionBox, "contentSize");
    gpu.mixUniforms.content = gl->GetUniformLocation(gpu.extensionMix, "content");
    gpu.mixUniforms.blurred = gl->GetUniformLocation(gpu.extensionMix, "blurred");
    gpu.mixUniforms.origin = gl->GetUniformLocation(gpu.extensionMix, "origin");
    gpu.mixUniforms.ramp = gl->GetUniformLocation(gpu.extensionMix, "ramp");
    gpu.mixUniforms.contentOrigin = gl->GetUniformLocation(gpu.extensionMix, "contentOrigin");
    gpu.mixUniforms.contentSize = gl->GetUniformLocation(gpu.extensionMix, "contentSize");
    return true;
}

static bool prepare(const struct O2GLESFunctions *gl)
{
    if (gpu.framebuffer != 0)
        return true;
    gl->GetError();
    gl->PixelStorei(O2GL_UNPACK_ALIGNMENT, 4);
    gl->PixelStorei(O2GL_UNPACK_ROW_LENGTH, 0);
    gl->GetIntegerv(GL_MAX_TEXTURE_SIZE, &gpu.maxTextureSize);
    if (!buildPrograms(gl) || !buildTables(gl)) {
        gpu.broken = true;
        return false;
    }
    gl->GenFramebuffers(1, &gpu.framebuffer);
    if (gpu.framebuffer == 0 || gl->GetError() != 0) {
        gpu.broken = true;
        return false;
    }
    return true;
}

static bool attach(const struct O2GLESFunctions *gl, unsigned texture, int level)
{
    gl->BindFramebuffer(O2GL_FRAMEBUFFER, gpu.framebuffer);
    gl->FramebufferTexture2D(O2GL_FRAMEBUFFER, O2GL_COLOR_ATTACHMENT0, O2GL_TEXTURE_2D, texture, level);
    return gl->CheckFramebufferStatus(O2GL_FRAMEBUFFER) == O2GL_FRAMEBUFFER_COMPLETE;
}

static void bindTexture(const struct O2GLESFunctions *gl, int unit, unsigned texture)
{
    gl->ActiveTexture(O2GL_TEXTURE0 + (unsigned)unit);
    gl->BindTexture(O2GL_TEXTURE_2D, texture);
}

static int levelSize(int size, int level)
{
    size >>= level;
    return size > 1 ? size : 1;
}

static int levelCount(uint32_t blurLevels, int width, int height)
{
    int count = 1, limit = blurLevels > MAX_LEVELS ? MAX_LEVELS : (int)blurLevels;

    for (int l = 1; l < limit; l++) {
        count++;
        if (levelSize(width, l) == 1 && levelSize(height, l) == 1)
            break;
    }
    return count;
}

// the mip chain the blur levels live in: half floats, or 8 bit sRGB where half floats cannot be drawn into
static bool preparePyramid(const struct O2GLESFunctions *gl, int width, int height, int levels)
{
    if (gpu.pyramid != 0 && gpu.pyramidWidth == width && gpu.pyramidHeight == height && gpu.pyramidLevels >= levels)
        return true;
    if (gpu.pyramid != 0)
        gl->DeleteTextures(1, &gpu.pyramid);
    for (int attempt = gpu.pyramidFormat == GL_SRGB8_ALPHA8 ? 1 : 0; attempt < 2; attempt++) {
        unsigned internal = attempt == 0 ? GL_RGBA16F : GL_SRGB8_ALPHA8, type = attempt == 0 ? GL_HALF_FLOAT : O2GL_UNSIGNED_BYTE;

        gpu.pyramid = newTexture(gl, width, height, internal, GL_RGBA, type, NULL, GL_LINEAR_MIPMAP_LINEAR);
        for (int l = 1; l < levels; l++)
            gl->TexImage2D(O2GL_TEXTURE_2D, l, (int)internal, levelSize(width, l), levelSize(height, l), 0, GL_RGBA, type, NULL);
        gl->TexParameteri(O2GL_TEXTURE_2D, GL_TEXTURE_MAX_LEVEL, levels - 1);
        if (attach(gl, gpu.pyramid, 0)) {
            gpu.pyramidFormat = internal;
            gpu.pyramidType = type;
            gpu.pyramidWidth = width;
            gpu.pyramidHeight = height;
            gpu.pyramidLevels = levels;
            return true;
        }
        gl->DeleteTextures(1, &gpu.pyramid);
        gpu.pyramid = 0;
    }
    gpu.broken = true;
    return false;
}

static float uniformAt(const PDGlassMaterial *m, int offset)
{
    float f;

    memcpy(&f, m->uniforms + offset, 4);
    return f;
}

// the pixel rect a layer's material can change, as PDGlassComposite works it out
static void layerRegion(const PDGlassMaterial *material, const PDGlassShape *shapes, int count, double scale, int width,
                        int height, const int clip[4], int out[4])
{
    float invRadius = uniformAt(material, 76), opacity = uniformAt(material, 220);
    double reach = 6 + ((opacity > 0 && isfinite(invRadius) && invRadius > 0) ? 2.0 / invRadius + 10.0 : 0) + 4;
    double x0 = INFINITY, y0 = INFINITY, x1 = -INFINITY, y1 = -INFINITY;

    for (int i = 0; i < count; i++) {
        x0 = fmin(x0, shapes[i].x);
        y0 = fmin(y0, shapes[i].y);
        x1 = fmax(x1, shapes[i].x + shapes[i].width);
        y1 = fmax(y1, shapes[i].y + shapes[i].height);
    }
    out[0] = (int)floor((x0 - reach) * scale);
    out[1] = (int)floor((y0 - reach) * scale);
    out[2] = (int)ceil((x1 + reach) * scale);
    out[3] = (int)ceil((y1 + reach) * scale);
    out[0] = out[0] > clip[0] ? out[0] : clip[0];
    out[1] = out[1] > clip[1] ? out[1] : clip[1];
    out[2] = out[2] < clip[2] ? out[2] : clip[2];
    out[3] = out[3] < clip[3] ? out[3] : clip[3];
    out[0] = out[0] < 0 ? 0 : out[0];
    out[1] = out[1] < 0 ? 0 : out[1];
    out[2] = out[2] > width ? width : out[2];
    out[3] = out[3] > height ? height : out[3];
}

// a row of the shapes' geometry for the distance field, five texels a shape, and a row of their rects for the mix
static int uploadShapes(const struct O2GLESFunctions *gl, const PDGlassShape *shapes, const int *shapeLayers, int count,
                        double scale, int width, int height)
{
    int columns = 5 * count > 2 * count ? 5 * count : 2 * count, geometryCount = 0;
    float *data = calloc((size_t)columns * 2 * 4, sizeof(float));
    double extentW = width / scale, extentH = height / scale;
    const double affine[6] = { 1, 0, 0, 1, 0, 0 };

    if (data == NULL)
        return 0;
    for (int i = 0; i < count; i++) {
        const PDGlassShape *s = &shapes[i];
        double r = fmin(fmax(s->cornerRadius, 0), fmin(s->width, s->height) * 0.5);
        double origin[2] = { s->x, s->y }, size[2] = { s->width, s->height }, radii[4] = { r, r, r, r };
        PDGlassGeometry g;
        float *row1 = data + (size_t)columns * 4 + (size_t)i * 8;

        row1[0] = (float)s->x;
        row1[1] = (float)s->y;
        row1[2] = (float)s->width;
        row1[3] = (float)s->height;
        row1[4] = (float)s->cornerRadius;
        row1[5] = (float)(shapeLayers != NULL ? shapeLayers[i] : 0);
        if (s->width <= 0.5 || s->height <= 0.5 || !PDGlassAffineRectangle(extentW, extentH, origin, size, radii, true, affine, &g))
            continue;
        float *row0 = data + (size_t)geometryCount * 20;

        memcpy(row0, g.values, sizeof g.values);
        for (int k = 0; k < 3; k++) {
            row0[12 + k] = g.transform[0][k];
            row0[16 + k] = g.transform[1][k];
        }
        geometryCount++;
    }
    if (geometryCount > 0) {
        if (gpu.shapes == 0 || gpu.shapesWidth != columns) {
            if (gpu.shapes != 0)
                gl->DeleteTextures(1, &gpu.shapes);
            gpu.shapes = newTexture(gl, columns, 2, GL_RGBA32F, GL_RGBA, O2GL_FLOAT, data, O2GL_NEAREST);
            gpu.shapesWidth = columns;
        } else {
            gl->BindTexture(O2GL_TEXTURE_2D, gpu.shapes);
            gl->TexSubImage2D(O2GL_TEXTURE_2D, 0, 0, 0, columns, 2, GL_RGBA, O2GL_FLOAT, data);
        }
    }
    free(data);
    return geometryCount;
}

static void scissorTo(const struct O2GLESFunctions *gl, const int clip[4])
{
    gl->Enable(O2GL_SCISSOR_TEST);
    gl->Scissor(clip[0], clip[1], clip[2] - clip[0], clip[3] - clip[1]);
}

// the bitmap as the backdrop texture, in its own byte order where the device takes it, swapped when it is read otherwise
static bool uploadBackdrop(const struct O2GLESFunctions *gl, const PDGlassBitmap *backdrop, bool *swapped)
{
    int width = backdrop->width, height = backdrop->height;
    bool bgra = O2GLESDeviceHasBGRA(O2GLESDeviceShared());
    unsigned format = bgra ? O2GL_BGRA_EXT : GL_RGBA;

    if (width > gpu.maxTextureSize || height > gpu.maxTextureSize)
        return false;
    if (gpu.backdrop != 0 && (gpu.backdropWidth != width || gpu.backdropHeight != height)) {
        gl->DeleteTextures(1, &gpu.backdrop);
        gpu.backdrop = 0;
    }
    if (gpu.backdrop == 0) {
        gpu.backdrop = newTexture(gl, width, height, bgra ? O2GL_BGRA_EXT : O2GL_RGBA8, format, O2GL_UNSIGNED_BYTE, NULL, O2GL_NEAREST);
        gpu.backdropWidth = width;
        gpu.backdropHeight = height;
    }
    gl->BindTexture(O2GL_TEXTURE_2D, gpu.backdrop);
    gl->PixelStorei(O2GL_UNPACK_ALIGNMENT, 4);
    gl->PixelStorei(O2GL_UNPACK_ROW_LENGTH, (int)(backdrop->bytesPerRow / 4));
    gl->TexSubImage2D(O2GL_TEXTURE_2D, 0, 0, 0, width, height, format, O2GL_UNSIGNED_BYTE, backdrop->pixels);
    gl->PixelStorei(O2GL_UNPACK_ROW_LENGTH, 0);
    *swapped = !bgra;
    return true;
}

static bool run(const struct O2GLESFunctions *gl, unsigned source, int width, int height, bool swapped, double scale,
                const PDGlassShape *shapes, const int *shapeLayers, int count, const PDGlassMaterial *materials, int layerCount,
                double smoothness, const int clip[4], unsigned *texture)
{
    int levels = 1, geometryCount;

    if (width > gpu.maxTextureSize || height > gpu.maxTextureSize)
        return false;
    gl->GetError();

    // the pyramid, decoded at the top and blurred down as far as the deepest material reaches
    for (int l = 0; l < layerCount; l++) {
        int n = levelCount(materials[l].blur_levels, width, height);

        levels = n > levels ? n : levels;
    }
    if (!preparePyramid(gl, width, height, levels))
        return false;
    gl->Disable(O2GL_SCISSOR_TEST);
    gl->BindTexture(O2GL_TEXTURE_2D, gpu.pyramid);
    gl->TexParameteri(O2GL_TEXTURE_2D, GL_TEXTURE_BASE_LEVEL, 0);
    gl->TexParameteri(O2GL_TEXTURE_2D, GL_TEXTURE_MAX_LEVEL, 0);
    if (!attach(gl, gpu.pyramid, 0))
        return false;
    gl->Viewport(0, 0, width, height);
    gl->UseProgram(gpu.decode);
    bindTexture(gl, 0, source);
    bindTexture(gl, 1, gpu.decodeTable);
    gl->Uniform1i(gpu.decodeUniforms.backdrop, 0);
    gl->Uniform1i(gpu.decodeUniforms.table, 1);
    gl->Uniform1i(gpu.decodeUniforms.swapped, swapped ? 1 : 0);
    gl->DrawArrays(O2GL_TRIANGLE_STRIP, 0, 4);

    gl->UseProgram(gpu.downsample);
    gl->Uniform1i(gpu.downsampleUniforms.source, 0);
    bindTexture(gl, 0, gpu.pyramid);
    for (int l = 1; l < levels; l++) {
        int w = levelSize(width, l), h = levelSize(height, l);

        // the level above is the only one sampled while this one is drawn
        gl->TexParameteri(O2GL_TEXTURE_2D, GL_TEXTURE_BASE_LEVEL, l - 1);
        gl->TexParameteri(O2GL_TEXTURE_2D, GL_TEXTURE_MAX_LEVEL, l - 1);
        if (!attach(gl, gpu.pyramid, l))
            return false;
        gl->Viewport(0, 0, w, h);
        gl->Uniform2f(gpu.downsampleUniforms.size, (float)w, (float)h);
        gl->DrawArrays(O2GL_TRIANGLE_STRIP, 0, 4);
    }
    gl->BindTexture(O2GL_TEXTURE_2D, gpu.pyramid);
    gl->TexParameteri(O2GL_TEXTURE_2D, GL_TEXTURE_BASE_LEVEL, 0);
    gl->TexParameteri(O2GL_TEXTURE_2D, GL_TEXTURE_MAX_LEVEL, levels - 1);

    if ((geometryCount = uploadShapes(gl, shapes, shapeLayers, count, scale, width, height)) == 0)
        return false;

    // the targets are made first: a new texture is bound to the active unit, where it would take an input's place
    for (int l = 0; l < layerCount; l++)
        sizedTexture(gl, &gpu.outputs[l], &gpu.outputWidth[l], &gpu.outputHeight[l], width, height, O2GL_RGBA8, GL_RGBA,
                     O2GL_UNSIGNED_BYTE, O2GL_NEAREST);
    if (layerCount > 1)
        sizedTexture(gl, &gpu.outputs[OUTPUT_RESULT], &gpu.outputWidth[OUTPUT_RESULT], &gpu.outputHeight[OUTPUT_RESULT], width,
                     height, O2GL_RGBA8, GL_RGBA, O2GL_UNSIGNED_BYTE, O2GL_NEAREST);

    // each material over the clip, the backdrop's bytes kept where it draws nothing
    gl->UseProgram(gpu.shade);
    bindTexture(gl, 0, gpu.pyramid);
    bindTexture(gl, 1, source);
    bindTexture(gl, 2, gpu.shapes);
    bindTexture(gl, 3, gpu.encodeTable);
    gl->Uniform1i(gpu.shadeUniforms.pyramid, 0);
    gl->Uniform1i(gpu.shadeUniforms.backdrop, 1);
    gl->Uniform1i(gpu.shadeUniforms.shapes, 2);
    gl->Uniform1i(gpu.shadeUniforms.encode, 3);
    gl->Uniform1i(gpu.shadeUniforms.shapeCount, geometryCount);
    gl->Uniform1i(gpu.shadeUniforms.swapped, swapped ? 1 : 0);
    gl->Uniform1f(gpu.shadeUniforms.smoothness, (float)smoothness);
    gl->Uniform2f(gpu.shadeUniforms.size, (float)width, (float)height);
    for (int l = 0; l < layerCount; l++) {
        unsigned output = gpu.outputs[l];
        uint32_t words[80], extension[8] = { 0 };
        int region[4];

        memcpy(words, materials[l].uniforms, sizeof words);
        memcpy(extension, materials[l].extension, sizeof materials[l].extension);
        layerRegion(&materials[l], shapes, count, scale, width, height, clip, region);
        if (!attach(gl, output, 0))
            return false;
        gl->Viewport(0, 0, width, height);
        scissorTo(gl, clip);
        for (int i = 0; i < 20; i++)
            gl->Uniform4ui(gpu.shadeUniforms.material[i], words[4 * i], words[4 * i + 1], words[4 * i + 2], words[4 * i + 3]);
        for (int i = 0; i < 2; i++)
            gl->Uniform4ui(gpu.shadeUniforms.extension[i], extension[4 * i], extension[4 * i + 1], extension[4 * i + 2], extension[4 * i + 3]);
        gl->Uniform1f(gpu.shadeUniforms.maxLod, (float)(levelCount(materials[l].blur_levels, width, height) - 1));
        gl->Uniform4i(gpu.shadeUniforms.region, region[0], region[1], region[2], region[3]);
        gl->DrawArrays(O2GL_TRIANGLE_STRIP, 0, 4);
    }
    *texture = gpu.outputs[0];

    // the layers mixed by which shape is nearest
    if (layerCount > 1) {
        unsigned output = gpu.outputs[OUTPUT_RESULT];

        if (!attach(gl, output, 0))
            return false;
        gl->Viewport(0, 0, width, height);
        scissorTo(gl, clip);
        gl->UseProgram(gpu.blend);
        for (int l = 0; l < MAX_LAYERS; l++) {
            bindTexture(gl, l, gpu.outputs[l < layerCount ? l : 0]);
            gl->Uniform1i(gpu.blendUniforms.layers[l], l);
        }
        bindTexture(gl, MAX_LAYERS, gpu.shapes);
        gl->Uniform1i(gpu.blendUniforms.shapes, MAX_LAYERS);
        gl->Uniform1i(gpu.blendUniforms.shapeCount, count);
        gl->Uniform1i(gpu.blendUniforms.layerCount, layerCount);
        gl->Uniform1f(gpu.blendUniforms.scale, (float)scale);
        gl->Uniform1f(gpu.blendUniforms.falloff, (float)(fmax(smoothness, 8) * 0.25));
        gl->DrawArrays(O2GL_TRIANGLE_STRIP, 0, 4);
        *texture = output;
    }
    return gl->GetError() == 0;
}

// Onyx2D's ops set what they draw with themselves, but take the scissor as off, unit 0 as active and no program bound
static void restoreState(const struct O2GLESFunctions *gl)
{
    gl->Disable(O2GL_SCISSOR_TEST);
    gl->UseProgram(0);
    gl->BindFramebuffer(O2GL_FRAMEBUFFER, 0);
    gl->ActiveTexture(O2GL_TEXTURE0);
    gl->PixelStorei(O2GL_UNPACK_ALIGNMENT, 4);
    gl->PixelStorei(O2GL_UNPACK_ROW_LENGTH, 0);
    gl->PixelStorei(O2GL_PACK_ALIGNMENT, 4);
    gl->PixelStorei(O2GL_PACK_ROW_LENGTH, 0);
}

// the device made current and the renderer's objects ready, or NULL; the device is left locked when it is returned
static const struct O2GLESFunctions *begin(O2GLESDevice *device)
{
    const struct O2GLESFunctions *gl;

    if (device == NULL || disabled())
        return NULL;
    O2GLESDeviceLock(device);
    if (!O2GLESDeviceMakeCurrent(device)) {
        O2GLESDeviceUnlock(device);
        return NULL;
    }
    gl = O2GLESDeviceFunctions(device);
    if (gpu.generation != O2GLESDeviceGeneration(device))
        forget(O2GLESDeviceGeneration(device));
    if (gpu.broken || !prepare(gl)) {
        restoreState(gl);
        O2GLESDeviceUnlock(device);
        return NULL;
    }
    return gl;
}

static void end(O2GLESDevice *device, const struct O2GLESFunctions *gl)
{
    restoreState(gl);
    O2GLESDeviceUnlock(device);
}

// what both composites take: shapes and layers that fit, and a clip brought inside the backdrop that leaves something
static bool acceptable(int width, int height, int count, const int *shapeLayers, int layerCount, double scale, int clipX, int clipY,
                       int clipWidth, int clipHeight, int clip[4])
{
    if (width < 1 || height < 1 || count < 1 || count > MAX_SHAPES || layerCount < 1 || layerCount > MAX_LAYERS || !(scale > 0))
        return false;
    for (int i = 0; i < count; i++)
        if (shapeLayers != NULL && (shapeLayers[i] < 0 || shapeLayers[i] >= layerCount))
            return false;
    clip[0] = clipX < 0 ? 0 : clipX;
    clip[1] = clipY < 0 ? 0 : clipY;
    clip[2] = clipX + clipWidth > width ? width : clipX + clipWidth;
    clip[3] = clipY + clipHeight > height ? height : clipY + clipHeight;
    return clip[0] < clip[2] && clip[1] < clip[3];
}

bool PDGlassCompositeGPU(const PDGlassBitmap *backdrop, double scale, const PDGlassShape *shapes, const int *shapeLayers, int count,
                         const PDGlassMaterial *materials, int layerCount, double smoothness, int clipX, int clipY, int clipWidth,
                         int clipHeight, unsigned *texture)
{
    O2GLESDevice *device = O2GLESDeviceShared();
    const struct O2GLESFunctions *gl;
    int clip[4];
    bool ok = false, swapped = false;

    if (backdrop->pixels == NULL || (backdrop->bytesPerRow & 3) != 0 ||
        !acceptable(backdrop->width, backdrop->height, count, shapeLayers, layerCount, scale, clipX, clipY, clipWidth, clipHeight, clip) ||
        (gl = begin(device)) == NULL)
        return false;
    if (uploadBackdrop(gl, backdrop, &swapped))
        ok = run(gl, gpu.backdrop, backdrop->width, backdrop->height, swapped, scale, shapes, shapeLayers, count, materials, layerCount,
                 smoothness, clip, texture);
    end(device, gl);
    return ok;
}

bool PDGlassCompositeTextureGPU(unsigned backdrop, int width, int height, double scale, const PDGlassShape *shapes,
                                const int *shapeLayers, int count, const PDGlassMaterial *materials, int layerCount, double smoothness,
                                int clipX, int clipY, int clipWidth, int clipHeight, unsigned *texture)
{
    O2GLESDevice *device = O2GLESDeviceShared();
    const struct O2GLESFunctions *gl;
    int clip[4];
    bool ok;

    if (backdrop == 0 || !acceptable(width, height, count, shapeLayers, layerCount, scale, clipX, clipY, clipWidth, clipHeight, clip) ||
        (gl = begin(device)) == NULL)
        return false;
    ok = run(gl, backdrop, width, height, false, scale, shapes, shapeLayers, count, materials, layerCount, smoothness, clip, texture);
    end(device, gl);
    return ok;
}

static bool runExtension(const struct O2GLESFunctions *gl, unsigned content, int contentWidth, int contentHeight, int contentX,
                         int contentY, const int box[4], const int strip[4], int radius, unsigned *texture)
{
    int width = box[2] - box[0], height = box[3] - box[1];
    unsigned ping, pong, out;

    // the targets are made first: a new texture is bound to the active unit, where it would take an input's place
    ping = sizedTexture(gl, &gpu.strips[0], &gpu.stripWidth[0], &gpu.stripHeight[0], width, height, O2GL_RGBA8, GL_RGBA,
                        O2GL_UNSIGNED_BYTE, O2GL_NEAREST);
    pong = sizedTexture(gl, &gpu.strips[1], &gpu.stripWidth[1], &gpu.stripHeight[1], width, height, O2GL_RGBA8, GL_RGBA,
                        O2GL_UNSIGNED_BYTE, O2GL_NEAREST);
    out = sizedTexture(gl, &gpu.strips[2], &gpu.stripWidth[2], &gpu.stripHeight[2], width, height, O2GL_RGBA8, GL_RGBA,
                       O2GL_UNSIGNED_BYTE, O2GL_NEAREST);
    gl->GetError();
    gl->Disable(O2GL_SCISSOR_TEST);

    // across, down, across, down, across, down: each pass from the one before, the first from the reflected content
    gl->UseProgram(gpu.extensionBox);
    gl->Uniform1i(gpu.boxUniforms.source, 0);
    gl->Uniform1i(gpu.boxUniforms.radius, radius);
    gl->Uniform4i(gpu.boxUniforms.origin, box[0], box[1], 0, 0);
    gl->Uniform4i(gpu.boxUniforms.boxSize, width, height, 0, 0);
    gl->Uniform4i(gpu.boxUniforms.contentOrigin, contentX, contentY, 0, 0);
    gl->Uniform4i(gpu.boxUniforms.contentSize, contentWidth, contentHeight, 0, 0);
    for (int pass = 0; pass < 6; pass++) {
        if (!attach(gl, pass % 2 == 0 ? ping : pong, 0))
            return false;
        gl->Viewport(0, 0, width, height);
        bindTexture(gl, 0, pass == 0 ? content : pass % 2 == 1 ? ping : pong);
        gl->Uniform1i(gpu.boxUniforms.mirrored, pass == 0);
        gl->Uniform1i(gpu.boxUniforms.horizontal, pass % 2 == 0);
        gl->DrawArrays(O2GL_TRIANGLE_STRIP, 0, 4);
    }

    if (!attach(gl, out, 0))
        return false;
    gl->Viewport(0, 0, width, height);
    gl->Enable(O2GL_SCISSOR_TEST);
    gl->Scissor(strip[0] - box[0], strip[1] - box[1], strip[2] - strip[0], strip[3] - strip[1]);
    gl->UseProgram(gpu.extensionMix);
    bindTexture(gl, 0, content);
    bindTexture(gl, 1, pong);
    gl->Uniform1i(gpu.mixUniforms.content, 0);
    gl->Uniform1i(gpu.mixUniforms.blurred, 1);
    gl->Uniform1f(gpu.mixUniforms.ramp, 3.0f * radius);
    gl->Uniform4i(gpu.mixUniforms.origin, box[0], box[1], 0, 0);
    gl->Uniform4i(gpu.mixUniforms.contentOrigin, contentX, contentY, 0, 0);
    gl->Uniform4i(gpu.mixUniforms.contentSize, contentWidth, contentHeight, 0, 0);
    gl->DrawArrays(O2GL_TRIANGLE_STRIP, 0, 4);
    *texture = out;
    return gl->GetError() == 0;
}

bool PDBackgroundExtensionGPU(unsigned content, int contentWidth, int contentHeight, int contentX, int contentY, const int box[4],
                              const int strip[4], int radius, unsigned *texture)
{
    O2GLESDevice *device = O2GLESDeviceShared();
    const struct O2GLESFunctions *gl;
    bool ok;

    if (content == 0 || contentWidth < 1 || contentHeight < 1 || radius < 1 || box[0] >= box[2] || box[1] >= box[3] ||
        strip[0] < box[0] || strip[1] < box[1] || strip[2] > box[2] || strip[3] > box[3] || strip[0] >= strip[2] ||
        strip[1] >= strip[3] || (gl = begin(device)) == NULL)
        return false;
    ok = box[2] - box[0] <= gpu.maxTextureSize && box[3] - box[1] <= gpu.maxTextureSize &&
         runExtension(gl, content, contentWidth, contentHeight, contentX, contentY, box, strip, radius, texture);
    end(device, gl);
    return ok;
}

bool PDGlassReadGPU(unsigned texture, PDGlassBitmap *bitmap, int clipX, int clipY, int clipWidth, int clipHeight)
{
    O2GLESDevice *device = O2GLESDeviceShared();
    const struct O2GLESFunctions *gl;
    bool ok = false;

    if (device == NULL || texture == 0 || clipX < 0 || clipY < 0 || clipWidth < 1 || clipHeight < 1 ||
        clipX + clipWidth > bitmap->width || clipY + clipHeight > bitmap->height || (bitmap->bytesPerRow & 3) != 0)
        return false;
    O2GLESDeviceLock(device);
    if (O2GLESDeviceMakeCurrent(device) && gpu.generation == O2GLESDeviceGeneration(device)) {
        gl = O2GLESDeviceFunctions(device);
        gl->GetError();
        if (attach(gl, texture, 0)) {
            uint8_t *start = (uint8_t *)bitmap->pixels + (size_t)clipY * bitmap->bytesPerRow + (size_t)clipX * 4;

            gl->PixelStorei(O2GL_PACK_ALIGNMENT, 4);
            gl->PixelStorei(O2GL_PACK_ROW_LENGTH, (int)(bitmap->bytesPerRow / 4));
            gl->ReadPixels(clipX, clipY, clipWidth, clipHeight, GL_RGBA, O2GL_UNSIGNED_BYTE, start);
            ok = gl->GetError() == 0;
            // read as R G B A, held as B G R A
            for (int y = 0; ok && y < clipHeight; y++) {
                uint8_t *p = start + (size_t)y * bitmap->bytesPerRow;

                for (int x = 0; x < clipWidth; x++, p += 4) {
                    uint8_t r = p[0];

                    p[0] = p[2];
                    p[2] = r;
                }
            }
        }
        restoreState(gl);
    }
    O2GLESDeviceUnlock(device);
    return ok;
}
