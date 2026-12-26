// NSGlassEffectView.m - glass drawn from the views behind it, refracted and blurred by the Liquid Glass material
// Copyright (c) 2026 The PureDarwin Project, SPDX-License-Identifier: MPL-2.0 OR BSD-2-Clause
// Copyright (c) 2026 The NextDarwin Project

// A glass view draws the views behind it again into a bitmap, runs the material over that bitmap and writes the result
// where the glass and its shadow fall, in its turn of the window's back to front drawing. A container draws its content
// with the glass views in it held back, then their merged glass over it, then the glass views' own content on top.
#import <AppKit/NSGlassEffectView.h>
#import <AppKit/NSAppearance.h>
#import <AppKit/NSColor.h>
#import <AppKit/NSColorSpace.h>
#import <AppKit/NSGraphicsContext.h>
#import <AppKit/NSWindow.h>
#import <AppKit/NSModernAppKit.h>
#import <AppKit/NSView-Private.h>
#import <AppKit/PDGlassRenderer.h>
#import <AppKit/PDAnimator.h>
#import <Onyx2D/O2Context_gles.h>
#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <objc/runtime.h>
#include <math.h>
#include <stdlib.h>

@interface NSView (PDBackdropPolicy)
- (BOOL)_pdNeedsRedisplayAfterView:(NSView *)drawn drewWindowRect:(NSRect)rect;
- (NSRect)_pdBackdropWindowRect;
- (BOOL)_pdCoversView:(NSView *)view;
@end

@interface NSGlassEffectContainerView (PDGlass)
- (BOOL)_pdDefersMembers;
- (BOOL)_pdDrawsMembers;
- (NSArray *)_pdMembers;
@end

@interface NSGlassEffectView (PDGlass)
- (NSGlassEffectContainerView *)_pdContainer;
- (PDGlassStyle)_pdGlassStyle;
@end

static char PDBackdropViewsKey;

static NSMutableArray *backdropViews(NSWindow *window, BOOL create)
{
    NSMutableArray *views = objc_getAssociatedObject(window, &PDBackdropViewsKey);

    if (views == nil && create) {
        views = [NSMutableArray array];
        objc_setAssociatedObject(window, &PDBackdropViewsKey, views, OBJC_ASSOCIATION_RETAIN);
    }
    return views;
}

void PDRegisterBackdropView(NSView *view, NSWindow *window)
{
    NSMutableArray *views;

    if (window == nil || view == nil)
        return;
    views = backdropViews(window, YES);
    for (NSValue *value in views)
        if ([value nonretainedObjectValue] == view)
            return;
    [views addObject:[NSValue valueWithNonretainedObject:view]];
}

void PDUnregisterBackdropView(NSView *view, NSWindow *window)
{
    NSMutableArray *views = backdropViews(window, NO);

    for (NSUInteger i = [views count]; i > 0; i--)
        if ([[views objectAtIndex:i - 1] nonretainedObjectValue] == view)
            [views removeObjectAtIndex:i - 1];
}

// whether a is drawn after b: a descendant after its ancestor, otherwise by the order of the siblings their lines part at
static BOOL viewIsInFront(NSView *a, NSView *b)
{
    NSMutableArray *pa = [NSMutableArray array], *pb = [NSMutableArray array];
    NSUInteger i = 0;

    for (NSView *v = a; v != nil; v = [v superview])
        [pa insertObject:v atIndex:0];
    for (NSView *v = b; v != nil; v = [v superview])
        [pb insertObject:v atIndex:0];
    while (i < [pa count] && i < [pb count] && [pa objectAtIndex:i] == [pb objectAtIndex:i])
        i++;
    if (i == 0)
        return NO;
    if (i == [pa count])
        return NO;
    if (i == [pb count])
        return YES;
    NSArray *siblings = [[pa objectAtIndex:i - 1] _pdSubviewsInDisplayOrder];
    return [siblings indexOfObjectIdenticalTo:[pa objectAtIndex:i]] > [siblings indexOfObjectIdenticalTo:[pb objectAtIndex:i]];
}

static int suspendCount;
static NSView *pendingView;
static NSRect pendingRect;

void PDSuspendBackdropUpdates(void)
{
    suspendCount++;
}

void PDResumeBackdropUpdates(void)
{
    if (suspendCount > 0 && --suspendCount == 0 && pendingView != nil) {
        NSView *view = pendingView;

        pendingView = nil;
        PDBackdropDidChange(view, pendingRect);
        [view release];
    }
}

void PDBackdropDidChange(NSView *drawn, NSRect windowRect)
{
    NSWindow *window = [drawn window];
    NSArray *views = backdropViews(window, NO);

    if ([views count] == 0 || NSIsEmptyRect(windowRect))
        return;
    if (suspendCount > 0) {
        if (pendingView == nil) {
            pendingView = [drawn retain];
            pendingRect = windowRect;
        } else {
            pendingRect = NSUnionRect(pendingRect, windowRect);
        }
        return;
    }
    // each redisplay is of views further forward, a few levels cover glass on glass; more would be a cycle
    static int depth;
    if (depth >= 4)
        return;
    depth++;
    for (NSValue *value in [[views copy] autorelease]) {
        NSView *view = [value nonretainedObjectValue];

        if (view == drawn || [view window] != window || [view isHiddenOrHasHiddenAncestor])
            continue;
        if (![view _pdNeedsRedisplayAfterView:drawn drewWindowRect:windowRect])
            continue;
        NSView *opaque = [view opaqueAncestor];
        NSRect rect = [opaque convertRect:[view _pdBackdropWindowRect] fromView:nil];

        [opaque displayRectIgnoringOpacity:rect];
    }
    depth--;
}

BOOL PDBackdropViewsCover(NSView *view)
{
    NSWindow *window = [view window];

    for (NSValue *value in backdropViews(window, NO)) {
        NSView *other = [value nonretainedObjectValue];

        if (other != view && [other window] == window && ![other isHiddenOrHasHiddenAncestor] && [other _pdCoversView:view])
            return YES;
    }
    return NO;
}

static NSRect windowVisibleRect(NSView *view)
{
    return [view convertRect:[view visibleRect] toView:nil];
}

#define PDOffscreenKept 4

static struct {
    PDOffscreen surface;
    BOOL busy;
    unsigned long used;
} kept[PDOffscreenKept];
static unsigned long offscreenClock;

static void releaseOffscreen(PDOffscreen *offscreen)
{
    CGContextRelease(offscreen->context);
    free(offscreen->bytes);
}

BOOL PDOffscreenTake(int width, int height, BOOL gpu, PDOffscreen *out)
{
    if (width < 1 || height < 1)
        return NO;
    for (int i = 0; i < PDOffscreenKept; i++) {
        if (kept[i].surface.context == NULL || kept[i].busy || kept[i].surface.width != width || kept[i].surface.height != height ||
            kept[i].surface.gpu != gpu)
            continue;
        kept[i].busy = YES;
        kept[i].used = ++offscreenClock;
        *out = kept[i].surface;
        CGContextClearRect(out->context, CGRectMake(0, 0, width, height));
        CGContextSaveGState(out->context);
        return YES;
    }
    memset(out, 0, sizeof *out);
    if ((out->bytes = calloc((size_t)width * height, 4)) == NULL)
        return NO;
    out->width = width;
    out->height = height;
    if (gpu)
        out->context = (CGContextRef)O2GLESContextCreate(out->bytes, width, height);
    out->gpu = out->context != NULL;
    if (out->context == NULL) {
        CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();

        out->context = CGBitmapContextCreate(out->bytes, width, height, 8, (size_t)width * 4, space,
                                             kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Host);
        CGColorSpaceRelease(space);
    }
    if (out->context == NULL) {
        free(out->bytes);
        return NO;
    }
    CGContextSaveGState(out->context);
    return YES;
}

// a surface given back is kept in a free place, or in that of the one used longest ago, which goes
void PDOffscreenGive(PDOffscreen *offscreen)
{
    int slot = -1;

    CGContextRestoreGState(offscreen->context);
    for (int i = 0; i < PDOffscreenKept; i++)
        if (kept[i].surface.context == offscreen->context) {
            kept[i].busy = NO;
            return;
        }
    for (int i = 0; i < PDOffscreenKept && slot < 0; i++)
        if (kept[i].surface.context == NULL)
            slot = i;
    for (int i = 0; i < PDOffscreenKept && slot < 0; i++)
        if (!kept[i].busy && (slot < 0 || kept[i].used < kept[slot].used))
            slot = i;
    if (slot < 0) {
        releaseOffscreen(offscreen);
        return;
    }
    if (kept[slot].surface.context != NULL)
        releaseOffscreen(&kept[slot].surface);
    kept[slot].surface = *offscreen;
    kept[slot].busy = NO;
    kept[slot].used = ++offscreenClock;
}

unsigned PDOffscreenTexture(PDOffscreen *offscreen)
{
    return offscreen->gpu ? O2GLESContextTexture((O2ContextRef)offscreen->context) : 0;
}

void PDOffscreenSynchronize(PDOffscreen *offscreen)
{
    if (offscreen->gpu)
        CGContextSynchronize(offscreen->context);
}

CGImageRef PDOffscreenCreateImage(PDOffscreen *offscreen)
{
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    CGContextRef bitmap = CGBitmapContextCreate(offscreen->bytes, offscreen->width, offscreen->height, 8, (size_t)offscreen->width * 4,
                                                space, kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Host);
    CGImageRef image = bitmap != NULL ? CGBitmapContextCreateImage(bitmap) : NULL;

    CGContextRelease(bitmap);
    CGColorSpaceRelease(space);
    return image;
}

static BOOL sameStyle(PDGlassStyle a, PDGlassStyle b)
{
    return a.role == b.role && a.dark == b.dark && a.hasTint == b.hasTint &&
           (!a.hasTint || memcmp(a.tint, b.tint, sizeof a.tint) == 0);
}

// glass that merges: the same material but for its tint, which only colours the face
static BOOL mergingStyles(PDGlassStyle a, PDGlassStyle b)
{
    return a.role == b.role && a.dark == b.dark;
}

#define PDGlassMaximumLayers 8

// the backdrop composited with the material of each distinct style, mixed by which shape is nearest when there is more
// than one. Asked for a texture, on the GPU, from the backdrop's own texture when it has one (source) and its pixels
// otherwise, the result left in *texture; on the CPU when not, the bitmap holding the result
static BOOL compositeStyles(PDGlassBitmap *pixels, unsigned source, double scale, const PDGlassShape *shapes, const PDGlassStyle *styles,
                            NSUInteger count, CGFloat smoothness, int cx, int cy, int cw, int ch, unsigned *texture)
{
    PDGlassStyle distinct[PDGlassMaximumLayers];
    PDGlassMaterial materials[PDGlassMaximumLayers];
    PDGlassBitmap layers[PDGlassMaximumLayers];
    int *shapeLayers = calloc(count, sizeof *shapeLayers), layerCount = 0;
    size_t bytes = pixels->bytesPerRow * (size_t)pixels->height;
    uint8_t *store = NULL;
    BOOL ok = YES;

    if (shapeLayers == NULL)
        return NO;
    for (NSUInteger i = 0; i < count; i++) {
        int layer = 0;

        while (layer < layerCount && !sameStyle(distinct[layer], styles[i]))
            layer++;
        if (layer == layerCount) {
            if (layerCount == PDGlassMaximumLayers)
                layer = 0;
            else
                distinct[layerCount++] = styles[i];
        }
        shapeLayers[i] = layer;
    }
    for (int l = 0; l < layerCount && ok; l++)
        ok = PDGlassMaterialForShapes(shapes, (int)count, pixels->width, pixels->height, scale, &distinct[l], &materials[l]);
    if (!ok) {
        free(shapeLayers);
        return NO;
    }

    if (texture != NULL) {
        *texture = 0;
        if (source != 0)
            ok = PDGlassCompositeTextureGPU(source, pixels->width, pixels->height, scale, shapes, shapeLayers, (int)count, materials,
                                            layerCount, smoothness, cx, cy, cw, ch, texture);
        else
            ok = PDGlassCompositeGPU(pixels, scale, shapes, shapeLayers, (int)count, materials, layerCount, smoothness, cx, cy, cw, ch,
                                     texture);
        free(shapeLayers);
        return ok;
    }

    if (layerCount == 1) {
        ok = PDGlassComposite(pixels, scale, shapes, (int)count, smoothness, &materials[0], cx, cy, cw, ch);
        free(shapeLayers);
        return ok;
    }
    if ((store = malloc(bytes * layerCount)) == NULL) {
        free(shapeLayers);
        return NO;
    }
    for (int l = 0; l < layerCount && ok; l++) {
        layers[l] = *pixels;
        layers[l].pixels = (uint32_t *)(store + bytes * l);
        memcpy(layers[l].pixels, pixels->pixels, bytes);
        ok = PDGlassComposite(&layers[l], scale, shapes, (int)count, smoothness, &materials[l], cx, cy, cw, ch);
    }
    if (ok)
        ok = PDGlassBlendLayers(pixels, layers, layerCount, shapes, shapeLayers, (int)count, scale, smoothness, cx, cy, cw, ch);
    free(store);
    free(shapeLayers);
    return ok;
}

// glass in windowRects drawn into the current context, which drawer is focused in: what lies behind it is drawn again into a
// bitmap at the context's resolution, the material runs over it and the part within reach of the glass is written back
static void drawGlassRects(NSView *drawer, const NSRect *windowRects, const CGFloat *radii, const PDGlassStyle *styles,
                           NSUInteger count, CGFloat smoothness, NSRect dirty, BOOL includeDrawer, BOOL (^excluded)(NSView *))
{
    NSGraphicsContext *context = [NSGraphicsContext currentContext];
    CGContextRef port = [context graphicsPort];
    PDGlassShape *shapes;
    CGRect *deviceShapes;
    double reach = 0, margin = 0;

    if (port == NULL || count == 0)
        return;
    CGAffineTransform toDevice = CGAffineTransformConcat(CGAffineTransformInvert([drawer transformToWindow]), CGContextGetCTM(port));
    double scale = sqrt(fabs(toDevice.a * toDevice.d - toDevice.b * toDevice.c));
    if (!(scale > 0))
        return;

    shapes = calloc(count, sizeof *shapes);
    deviceShapes = calloc(count, sizeof *deviceShapes);
    if (shapes == NULL || deviceShapes == NULL) {
        free(shapes);
        free(deviceShapes);
        return;
    }
    CGRect union_ = CGRectNull;
    for (NSUInteger i = 0; i < count; i++) {
        NSRect r = windowRects[i];
        CGFloat radius = MIN(MAX(radii[i], 0), MIN(r.size.width, r.size.height) / 2);

        deviceShapes[i] = CGRectApplyAffineTransform(NSRectToCGRect(r), toDevice);
        shapes[i] = (PDGlassShape){ 0, 0, r.size.width, r.size.height, radius };
        union_ = CGRectUnion(union_, deviceShapes[i]);
    }
    for (NSUInteger i = 0; i < count; i++) {
        double r, m;

        if (i > 0 && sameStyle(styles[i], styles[i - 1]))
            continue;
        PDGlassExtents(shapes, (int)count, scale, &styles[i], &r, &m);
        reach = MAX(reach, r);
        margin = MAX(margin, m);
    }

    // device space: the rect the glass may change, and the larger one the refraction reads from
    CGRect drawing = CGRectInset(union_, -reach * scale, -reach * scale);
    CGRect capture = CGRectIntegral(CGRectInset(drawing, -margin * scale, -margin * scale));
    NSView *root = drawer;
    while ([root superview] != nil)
        root = [root superview];
    CGRect window = CGRectIntegral(CGRectApplyAffineTransform(NSRectToCGRect([root convertRect:[root bounds] toView:nil]), toDevice));
    capture = CGRectIntersection(capture, window);
    CGRect clip = CGRectApplyAffineTransform(NSRectToCGRect(dirty), CGContextGetCTM(port));
    clip = CGRectIntersection(CGRectIntegral(clip), CGRectIntegral(drawing));
    clip = CGRectIntersection(clip, capture);
    if (CGRectIsEmpty(capture) || CGRectIsEmpty(clip)) {
        free(shapes);
        free(deviceShapes);
        return;
    }

    size_t width = (size_t)capture.size.width, height = (size_t)capture.size.height;
    // a window drawing on the GPU takes the glass as a texture there; anything else reads it back, where reads are quick.
    // The backdrop is drawn on the GPU too then, and read from there
    BOOL onGPU = [(id)port isKindOfClass:[O2Context_gles class]];
    BOOL wantsGPU = PDGlassGPUAvailable() && (onGPU || !O2GLESDeviceReadbackIsSlow(O2GLESDeviceShared()));
    PDOffscreen surface;

    if (!PDOffscreenTake((int)width, (int)height, wantsGPU, &surface)) {
        free(shapes);
        free(deviceShapes);
        return;
    }
    CGAffineTransform base = toDevice;
    base.tx -= capture.origin.x;
    base.ty -= capture.origin.y;
    NSGraphicsContext *offscreen = [NSGraphicsContext graphicsContextWithGraphicsPort:surface.context flipped:NO];
    PDDrawBackdrop(drawer, NSRectFromCGRect(CGRectApplyAffineTransform(capture, CGAffineTransformInvert(toDevice))), base,
                   offscreen, includeDrawer, excluded);

    // the renderer's points run down from the bitmap's top row
    for (NSUInteger i = 0; i < count; i++) {
        CGRect d = deviceShapes[i];

        shapes[i].x = (d.origin.x - capture.origin.x) / scale;
        shapes[i].y = (CGRectGetMaxY(capture) - CGRectGetMaxY(d)) / scale;
        shapes[i].width = d.size.width / scale;
        shapes[i].height = d.size.height / scale;
    }
    PDGlassBitmap pixels = { surface.bytes, (int)width, (int)height, width * 4 };
    int cx = (int)(clip.origin.x - capture.origin.x), cy = (int)(CGRectGetMaxY(capture) - CGRectGetMaxY(clip));
    int cw = (int)clip.size.width, ch = (int)clip.size.height;
    unsigned texture = 0;
    BOOL composited = NO;

    if (wantsGPU)
        composited = compositeStyles(&pixels, PDOffscreenTexture(&surface), scale, shapes, styles, count, smoothness, cx, cy, cw, ch, &texture);
    if (!composited) {
        PDOffscreenSynchronize(&surface);
        composited = compositeStyles(&pixels, 0, scale, shapes, styles, count, smoothness, cx, cy, cw, ch, NULL);
    }
    if (composited) {
        BOOL drawn = NO, ready = YES;

        CGContextSaveGState(port);
        CGContextSetCTM(port, CGAffineTransformIdentity);
        CGContextClipToRect(port, clip);
        // the texture holds the backdrop with the glass over it, so it goes over nothing, as the copy below does
        if (texture != 0 && onGPU) {
            CGContextClearRect(port, clip);
            drawn = O2ContextDrawGLESTexture((O2ContextRef)port, texture, (int)width, (int)height, NSRectFromCGRect(capture)) != 0;
        }
        if (!drawn && texture != 0 && !PDGlassReadGPU(texture, &pixels, cx, cy, cw, ch)) {
            PDOffscreenSynchronize(&surface);
            ready = compositeStyles(&pixels, 0, scale, shapes, styles, count, smoothness, cx, cy, cw, ch, NULL);
        }
        if (!drawn && ready) {
            CGImageRef image = PDOffscreenCreateImage(&surface);

            CGContextSetBlendMode(port, kCGBlendModeCopy);
            CGContextDrawImage(port, capture, image);
            CGImageRelease(image);
        }
        CGContextRestoreGState(port);
    }
    PDOffscreenGive(&surface);
    free(shapes);
    free(deviceShapes);
}

static void drawGlass(NSView *drawer, NSArray *glassViews, CGFloat smoothness, NSRect dirty, BOOL includeDrawer,
                      BOOL (^excluded)(NSView *))
{
    NSUInteger count = [glassViews count];
    NSRect *rects = calloc(count, sizeof *rects);
    CGFloat *radii = calloc(count, sizeof *radii);
    PDGlassStyle *styles = calloc(count, sizeof *styles);

    if (count > 0 && rects != NULL && radii != NULL && styles != NULL) {
        for (NSUInteger i = 0; i < count; i++) {
            NSGlassEffectView *glass = [glassViews objectAtIndex:i];

            rects[i] = [glass convertRect:[glass bounds] toView:nil];
            radii[i] = [glass cornerRadius];
            styles[i] = [glass _pdGlassStyle];
        }
        drawGlassRects(drawer, rects, radii, styles, count, smoothness, dirty, includeDrawer, excluded);
    }
    free(rects);
    free(radii);
    free(styles);
}

// the glass macOS 26 resolves a tint to: a system colour at 0.78 of its alpha in light, 0.8 in dark
static PDGlassStyle glassStyle(BOOL clear, BOOL dark, NSColor *tint)
{
    PDGlassStyle style = { clear ? PDGlassRoleClear : PDGlassRoleRegular, dark, NO, { 0, 0, 0, 0 }, 0.5f };
    NSColor *rgb = [tint colorUsingColorSpace:[NSColorSpace sRGBColorSpace]];

    if (rgb == nil && tint != nil)
        rgb = [tint colorUsingColorSpaceName:NSCalibratedRGBColorSpace];
    if (rgb != nil) {
        CGFloat r, g, b, a;

        [rgb getRed:&r green:&g blue:&b alpha:&a];
        a *= dark ? 0.80 : 0.78;
        if (a > 0) {
            style.hasTint = YES;
            style.tint[0] = (float)r;
            style.tint[1] = (float)g;
            style.tint[2] = (float)b;
            style.tint[3] = (float)a;
        }
    }
    return style;
}

void PDDrawGlass(NSView *view, NSRect rect, CGFloat cornerRadius, NSColor *tint, BOOL clear, NSRect dirty)
{
    NSRect windowRect = [view convertRect:rect toView:nil];

    PDGlassStyle style = glassStyle(clear, [[view effectiveAppearance] _isDark], tint);

    drawGlassRects(view, &windowRect, &cornerRadius, &style, 1, 0, dirty, NO, nil);
}

// how far the glass and its shadow reach past a shape of this size, and how much more the refraction reads
static void glassReach(NSSize size, CGFloat radius, PDGlassStyle style, double *reach, double *margin)
{
    PDGlassShape shape = { 0, 0, size.width, size.height, MIN(radius, MIN(size.width, size.height) / 2) };

    *reach = 0;
    *margin = 0;
    if (size.width > 0.5 && size.height > 0.5)
        PDGlassExtents(&shape, 1, 1, &style, reach, margin);
}

static void adoptContentView(NSView *container, NSView **slot, NSView *view)
{
    if (view == *slot)
        return;
    [*slot removeFromSuperview];
    [*slot release];
    *slot = [view retain];
    if (view != nil) {
        [view setFrame:[container bounds]];
        [view setAutoresizingMask:NSViewWidthSizable | NSViewHeightSizable];
        [container addSubview:view];
    }
}

@implementation NSGlassEffectView {
    NSSize _extentSize;
    CGFloat _extentRadius;
    PDGlassStyle _extentStyle;
    double _reach, _margin;
    NSAppearance *_contentAppearance;
}

- (instancetype)initWithFrame:(NSRect)frame
{
    if ((self = [super initWithFrame:frame]) == nil)
        return nil;
    _style = NSGlassEffectViewStyleRegular;
    return self;
}

- (instancetype)initWithCoder:(NSCoder *)coder
{
    if ((self = [super initWithCoder:coder]) == nil)
        return nil;
    if ([[self subviews] count] > 0)
        _contentView = [[[self subviews] objectAtIndex:0] retain];
    return self;
}

- (void)dealloc
{
    [_contentView release];
    [_tintColor release];
    [_contentAppearance release];
    [super dealloc];
}

- (BOOL)isOpaque
{
    return NO;
}

- (NSView *)contentView
{
    return _contentView;
}

- (void)setContentView:(NSView *)view
{
    if (view == _contentView)
        return;
    if ([_contentView appearance] == _contentAppearance)
        [_contentView setAppearance:nil];
    [_contentAppearance release];
    _contentAppearance = nil;
    adoptContentView(self, &_contentView, view);
    [self _pdUpdateContentAppearance];
    [self invalidateIntrinsicContentSize];
    [self _pdInvalidateGlass];
}

- (CGFloat)cornerRadius
{
    return _cornerRadius;
}

- (void)setCornerRadius:(CGFloat)radius
{
    if (PDAnimatorWillSetValue(self, @"cornerRadius", PDAnimatedFloatValue(radius)))
        return;
    if (radius == _cornerRadius)
        return;
    [self _pdInvalidateGlass];
    _cornerRadius = radius;
    [self _pdInvalidateGlass];
}

- (NSColor *)tintColor
{
    return _tintColor;
}

- (void)setTintColor:(NSColor *)color
{
    if (PDAnimatorWillSetValue(self, @"tintColor", PDAnimatedColorValue(color)))
        return;
    if (color == _tintColor || [color isEqual:_tintColor])
        return;
    color = [color copy];
    [_tintColor release];
    _tintColor = color;
    [self _pdUpdateContentAppearance];
    [self _pdInvalidateGlass];
}

- (NSGlassEffectViewStyle)style
{
    return _style;
}

- (void)setStyle:(NSGlassEffectViewStyle)style
{
    if (style == _style)
        return;
    [self _pdInvalidateGlass];
    _style = style;
    [self _pdInvalidateGlass];
}

- (NSSize)intrinsicContentSize
{
    return _contentView != nil ? [_contentView intrinsicContentSize] : NSMakeSize(-1, -1);
}

// the shape and the tint animate, as the glass layer's do on macOS
+ (id)defaultAnimationForKey:(NSString *)key
{
    if ([key isEqualToString:@"cornerRadius"] || [key isEqualToString:@"tintColor"])
        return PDAnimatorDefaultAnimation();
    return [super defaultAnimationForKey:key];
}

- (NSGlassEffectContainerView *)_pdContainer
{
    for (NSView *view = [self superview]; view != nil; view = [view superview]) {
        if ([view isKindOfClass:[NSGlassEffectView class]])
            return nil;
        if ([view isKindOfClass:[NSGlassEffectContainerView class]]) {
            NSView *content = [(NSGlassEffectContainerView *)view contentView];

            return content != nil && (content == self || [self isDescendantOf:content]) ? (NSGlassEffectContainerView *)view : nil;
        }
    }
    return nil;
}

- (PDGlassStyle)_pdGlassStyle
{
    return glassStyle(_style == NSGlassEffectViewStyleClear, [[self effectiveAppearance] _isDark], _tintColor);
}

- (void)_pdUpdateExtents
{
    PDGlassStyle style = [self _pdGlassStyle];
    NSSize size = [self bounds].size;

    if (NSEqualSizes(size, _extentSize) && _cornerRadius == _extentRadius && sameStyle(style, _extentStyle))
        return;
    _extentSize = size;
    _extentRadius = _cornerRadius;
    _extentStyle = style;
    glassReach(size, _cornerRadius, style, &_reach, &_margin);
}

- (NSRect)_pdDrawingBounds
{
    if ([self _pdContainer] != nil)
        return [self bounds];
    [self _pdUpdateExtents];
    return NSInsetRect([self bounds], -_reach, -_reach);
}

- (NSRect)_pdVisibleDrawingRect
{
    NSView *superview = [self superview];

    if (superview == nil || [self isHiddenOrHasHiddenAncestor])
        return [self visibleRect];
    return NSIntersectionRect([self _pdDrawingBounds], [self convertRect:[superview _pdVisibleDrawingRect] fromView:superview]);
}

- (NSRect)_pdBackdropWindowRect
{
    return [self convertRect:[self _pdVisibleDrawingRect] toView:nil];
}

// the content reads on the glass: a dark tint gets the dark appearance unless the content view has its own
- (void)_pdUpdateContentAppearance
{
    NSAppearance *wanted = nil;

    if (_contentView == nil)
        return;
    if (_tintColor != nil) {
        NSColor *rgb = [_tintColor colorUsingColorSpaceName:NSCalibratedRGBColorSpace];
        CGFloat r, g, b, a;

        [rgb getRed:&r green:&g blue:&b alpha:&a];
        if (a > 0.5 && 0.2126 * r + 0.7152 * g + 0.0722 * b < 0.6)
            wanted = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
    }
    if ([_contentView appearance] != nil && [_contentView appearance] != _contentAppearance)
        return;
    [_contentView setAppearance:wanted];
    [wanted retain];
    [_contentAppearance release];
    _contentAppearance = wanted;
}

// in a container the glass is merged with its neighbours, and the joins between them lie outside any one of them
- (void)_pdInvalidateGlass
{
    NSGlassEffectContainerView *container = [self _pdContainer];
    NSView *superview = [self superview];

    if (container != nil)
        [container setNeedsDisplayInRect:[container _pdDrawingBounds]];
    else if (superview != nil)
        [superview setNeedsDisplayInRect:[self convertRect:[self _pdDrawingBounds] toView:superview]];
    else
        [self setNeedsDisplay:YES];
}

- (void)setFrameOrigin:(NSPoint)origin
{
    [self _pdInvalidateGlass];
    [super setFrameOrigin:origin];
    [self _pdInvalidateGlass];
}

- (void)setFrameSize:(NSSize)size
{
    [self _pdInvalidateGlass];
    [super setFrameSize:size];
    [self _pdInvalidateGlass];
}

- (void)viewWillMoveToSuperview:(NSView *)superview
{
    [self _pdInvalidateGlass];
    [super viewWillMoveToSuperview:superview];
}

- (void)viewWillMoveToWindow:(NSWindow *)window
{
    PDUnregisterBackdropView(self, [self window]);
    [super viewWillMoveToWindow:window];
}

- (void)viewDidMoveToWindow
{
    [super viewDidMoveToWindow];
    PDRegisterBackdropView(self, [self window]);
}

- (void)viewDidChangeEffectiveAppearance
{
    [self _pdInvalidateGlass];
}

- (void)displayRectIgnoringOpacity:(NSRect)rect
{
    NSGlassEffectContainerView *container = [self _pdContainer];

    if (container != nil && [container _pdDefersMembers])
        return;
    [super displayRectIgnoringOpacity:rect];
}

- (void)drawRect:(NSRect)rect
{
    NSGlassEffectContainerView *container = [self _pdContainer];

    if (container != nil && [container _pdDrawsMembers])
        return;
    drawGlass(self, [NSArray arrayWithObject:self], 0, rect, NO, nil);
}

- (BOOL)_pdNeedsRedisplayAfterView:(NSView *)drawn drewWindowRect:(NSRect)rect
{
    NSRect drawing;

    if ([self _pdContainer] != nil)
        return NO;
    [self _pdUpdateExtents];
    drawing = [self _pdBackdropWindowRect];
    if (!NSIntersectsRect(rect, NSInsetRect(drawing, -_margin, -_margin)))
        return NO;
    if (drawn == self || [drawn isDescendantOf:self])
        return NO;
    if ([self isDescendantOf:drawn])
        return !NSContainsRect(NSInsetRect(rect, -1, -1), drawing);
    return viewIsInFront(self, drawn);
}

- (BOOL)_pdCoversView:(NSView *)view
{
    return [self _pdContainer] == nil && viewIsInFront(self, view) &&
           NSIntersectsRect([self _pdBackdropWindowRect], windowVisibleRect(view));
}

@end

@implementation NSGlassEffectContainerView {
    BOOL _defersMembers;
    BOOL _drawsMembers;
}

- (instancetype)initWithCoder:(NSCoder *)coder
{
    if ((self = [super initWithCoder:coder]) == nil)
        return nil;
    if ([[self subviews] count] > 0)
        _contentView = [[[self subviews] objectAtIndex:0] retain];
    return self;
}

- (void)dealloc
{
    [_contentView release];
    [super dealloc];
}

- (BOOL)isOpaque
{
    return NO;
}

- (NSView *)contentView
{
    return _contentView;
}

- (void)setContentView:(NSView *)view
{
    adoptContentView(self, &_contentView, view);
    [self invalidateIntrinsicContentSize];
    [self setNeedsDisplay:YES];
}

- (CGFloat)spacing
{
    return _spacing;
}

- (void)setSpacing:(CGFloat)spacing
{
    if (PDAnimatorWillSetValue(self, @"spacing", PDAnimatedFloatValue(spacing)))
        return;
    if (spacing == _spacing)
        return;
    _spacing = MAX(spacing, 0);
    [self setNeedsDisplayInRect:[self _pdDrawingBounds]];
}

- (NSSize)intrinsicContentSize
{
    return _contentView != nil ? [_contentView intrinsicContentSize] : NSMakeSize(-1, -1);
}

// animating the spacing draws the glass views together or apart
+ (id)defaultAnimationForKey:(NSString *)key
{
    if ([key isEqualToString:@"spacing"])
        return PDAnimatorDefaultAnimation();
    return [super defaultAnimationForKey:key];
}

- (BOOL)_pdDefersMembers
{
    return _defersMembers;
}

- (BOOL)_pdDrawsMembers
{
    return _drawsMembers;
}

static void collectMembers(NSView *view, NSMutableArray *members)
{
    for (NSView *child in [view subviews]) {
        if ([child isHidden])
            continue;
        if ([child isKindOfClass:[NSGlassEffectView class]])
            [members addObject:child];
        else if (![child isKindOfClass:[NSGlassEffectContainerView class]])
            collectMembers(child, members);
    }
}

// the glass effect views in the content, back to front, a glass view's own content left to it
- (NSArray *)_pdMembers
{
    NSMutableArray *members = [NSMutableArray array];

    if (_contentView == nil || [_contentView isHidden])
        return members;
    if ([_contentView isKindOfClass:[NSGlassEffectView class]])
        [members addObject:_contentView];
    else
        collectMembers(_contentView, members);
    return members;
}

- (double)_pdReach:(double *)margin
{
    double reach = 0, m = 0;

    for (NSGlassEffectView *member in [self _pdMembers]) {
        double r, mm;

        glassReach([member bounds].size, [member cornerRadius], [member _pdGlassStyle], &r, &mm);
        reach = MAX(reach, r);
        m = MAX(m, mm);
    }
    if (margin != NULL)
        *margin = m;
    return reach;
}

- (NSRect)_pdDrawingBounds
{
    NSRect result = [self bounds];
    double reach = [self _pdReach:NULL];

    for (NSGlassEffectView *member in [self _pdMembers])
        result = NSUnionRect(result, NSInsetRect([member convertRect:[member bounds] toView:self], -reach, -reach));
    return result;
}

- (NSRect)_pdVisibleDrawingRect
{
    NSView *superview = [self superview];

    if (superview == nil || [self isHiddenOrHasHiddenAncestor])
        return [self visibleRect];
    return NSIntersectionRect([self _pdDrawingBounds], [self convertRect:[superview _pdVisibleDrawingRect] fromView:superview]);
}

- (NSRect)_pdBackdropWindowRect
{
    return [self convertRect:[self _pdVisibleDrawingRect] toView:nil];
}

- (void)viewWillMoveToWindow:(NSWindow *)window
{
    PDUnregisterBackdropView(self, [self window]);
    [super viewWillMoveToWindow:window];
}

- (void)viewDidMoveToWindow
{
    [super viewDidMoveToWindow];
    PDRegisterBackdropView(self, [self window]);
}

- (void)displayRectIgnoringOpacity:(NSRect)rect
{
    NSArray *members;

    rect = NSIntersectionRect(rect, [self _pdVisibleDrawingRect]);
    if (NSIsEmptyRect(rect) || ![self canDraw])
        return;
    PDSuspendBackdropUpdates();
    _defersMembers = YES;
    [super displayRectIgnoringOpacity:rect];
    _defersMembers = NO;

    members = [self _pdMembers];
    if ([members count] > 0) {
        NSMutableArray *groups = [NSMutableArray array];
        BOOL (^excluded)(NSView *) = ^BOOL(NSView *view) {
            return [members indexOfObjectIdenticalTo:view] != NSNotFound;
        };

        // glass views of one material merge, whatever their tints; glass of another material is a pass of its own
        for (NSGlassEffectView *member in members) {
            NSMutableArray *group = nil;

            for (NSMutableArray *candidate in groups)
                if (mergingStyles([[candidate objectAtIndex:0] _pdGlassStyle], [member _pdGlassStyle])) {
                    group = candidate;
                    break;
                }
            if (group == nil)
                [groups addObject:(group = [NSMutableArray array])];
            [group addObject:member];
        }
        [self lockFocus];
        CGContextClipToRect([[NSGraphicsContext currentContext] graphicsPort], NSRectToCGRect(rect));
        for (NSArray *group in groups)
            drawGlass(self, group, _spacing, rect, YES, excluded);
        [self unlockFocus];

        _drawsMembers = YES;
        for (NSGlassEffectView *member in members) {
            NSRect check = NSIntersectionRect([self convertRect:rect toView:member], [member bounds]);

            if (!NSIsEmptyRect(check))
                [member displayRectIgnoringOpacity:check];
        }
        _drawsMembers = NO;
        [[self window] flushWindow];
    }
    PDResumeBackdropUpdates();
}

- (BOOL)_pdNeedsRedisplayAfterView:(NSView *)drawn drewWindowRect:(NSRect)rect
{
    double margin = 0, reach = [self _pdReach:&margin];
    NSRect drawing = [self _pdBackdropWindowRect];

    (void)reach;
    if (!NSIntersectsRect(rect, NSInsetRect(drawing, -margin, -margin)))
        return NO;
    if (drawn == self)
        return NO;
    if ([self isDescendantOf:drawn])
        return !NSContainsRect(NSInsetRect(rect, -1, -1), drawing);
    if ([drawn isDescendantOf:self]) {
        // what the content draws lies under the glass, what a glass view's own content draws lies on it
        for (NSView *member in [self _pdMembers])
            if (drawn == member || [drawn isDescendantOf:member])
                return NO;
        return YES;
    }
    return viewIsInFront(self, drawn);
}

- (BOOL)_pdCoversView:(NSView *)view
{
    NSArray *members = [self _pdMembers];

    if ([members count] == 0)
        return NO;
    if ([view isDescendantOf:self]) {
        for (NSView *member in members)
            if (view == member || [view isDescendantOf:member])
                return NO;
    } else if (!viewIsInFront(self, view)) {
        return NO;
    }
    double reach = [self _pdReach:NULL];
    for (NSGlassEffectView *member in members)
        if (NSIntersectsRect(NSInsetRect([member convertRect:[member bounds] toView:nil], -reach, -reach), windowVisibleRect(view)))
            return YES;
    return NO;
}

@end
