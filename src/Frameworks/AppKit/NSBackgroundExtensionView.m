// NSBackgroundExtensionView.m - a view that extends its content to fill its own bounds
// Copyright (c) 2026 The NextDarwin Project, SPDX-License-Identifier: MPL-2.0 OR BSD-2-Clause

// After the content draws, each strip of the bounds outside it is filled from a snapshot of the content reflected
// across the nearest edge: sharp at the edge, so the content runs on, and blurred further out where the mirror shows.
// The content is drawn into a GPU surface where the window draws on the GPU, and the strips are worked out there; the
// code below does the same in memory otherwise
#import <AppKit/NSBackgroundExtensionView.h>
#import <AppKit/NSGraphicsContext.h>
#import <AppKit/NSWindow.h>
#import <AppKit/NSModernAppKit.h>
#import <AppKit/NSView-Private.h>
#import <AppKit/PDGlassRenderer.h>
#import <Onyx2D/O2Context_gles.h>
#import <CoreGraphics/CoreGraphics.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>

// the blur is three box passes of this radius, in points, close to a gaussian of 7.5 points
static const CGFloat PDExtensionBlurRadius = 7;

typedef struct {
    uint32_t *pixels;
    int width, height;
    size_t stride;
} PDImage;

static int reflect(int v, int n)
{
    int period = 2 * n;

    if (n <= 1)
        return 0;
    v %= period;
    if (v < 0)
        v += period;
    return v < n ? v : period - 1 - v;
}

// one box pass along rows (dx 1) or columns, premultiplied channels averaged with the window clamped at the ends
static void boxPass(uint32_t *src, uint32_t *dst, int width, int height, int radius, BOOL horizontal)
{
    int lines = horizontal ? height : width, length = horizontal ? width : height;
    int span = 2 * radius + 1;

    for (int line = 0; line < lines; line++) {
        uint32_t sum[4] = { 0, 0, 0, 0 };

#define AT(i) (horizontal ? src[(size_t)line * width + ((i) < 0 ? 0 : (i) >= length ? length - 1 : (i))] \
                          : src[(size_t)((i) < 0 ? 0 : (i) >= length ? length - 1 : (i)) * width + line])
        for (int i = -radius; i <= radius; i++) {
            uint32_t p = AT(i);

            for (int k = 0; k < 4; k++)
                sum[k] += (p >> (8 * k)) & 255;
        }
        for (int i = 0; i < length; i++) {
            uint32_t out = 0, add = AT(i + radius + 1), drop = AT(i - radius);

            for (int k = 0; k < 4; k++)
                out |= ((sum[k] + span / 2) / span) << (8 * k);
            if (horizontal)
                dst[(size_t)line * width + i] = out;
            else
                dst[(size_t)i * width + line] = out;
            for (int k = 0; k < 4; k++)
                sum[k] += ((add >> (8 * k)) & 255) - ((drop >> (8 * k)) & 255);
        }
#undef AT
    }
}

static void blur(uint32_t *pixels, int width, int height, int radius)
{
    uint32_t *scratch = malloc((size_t)width * height * 4);

    if (scratch == NULL || radius < 1)
        goto done;
    for (int pass = 0; pass < 3; pass++) {
        boxPass(pixels, scratch, width, height, radius, YES);
        boxPass(scratch, pixels, width, height, radius, NO);
    }
done:
    free(scratch);
}

static uint32_t mixPixel(uint32_t a, uint32_t b, float t)
{
    uint32_t out = 0;

    for (int k = 0; k < 4; k++) {
        float ca = (a >> (8 * k)) & 255, cb = (b >> (8 * k)) & 255;

        out |= (uint32_t)lrintf(ca + (cb - ca) * t) << (8 * k);
    }
    return out;
}

// fills strip of out, a bitmap of the whole bounds, from the content snapshot placed at content in it; rects in pixels
// from the top left
static void fillStrip(PDImage *out, const PDImage *content, CGRect contentRect, CGRect strip, int radius)
{
    int margin = 3 * radius + 1;
    int x0 = MAX(0, (int)CGRectGetMinX(strip) - margin), y0 = MAX(0, (int)CGRectGetMinY(strip) - margin);
    int x1 = MIN(out->width, (int)CGRectGetMaxX(strip) + margin), y1 = MIN(out->height, (int)CGRectGetMaxY(strip) + margin);
    int w = x1 - x0, h = y1 - y0, cx = (int)contentRect.origin.x, cy = (int)contentRect.origin.y;
    uint32_t *mirror, *blurred;

    if (w <= 0 || h <= 0 || content->width < 1 || content->height < 1)
        return;
    mirror = malloc((size_t)w * h * 4);
    blurred = malloc((size_t)w * h * 4);
    if (mirror == NULL || blurred == NULL) {
        free(mirror);
        free(blurred);
        return;
    }
    for (int y = 0; y < h; y++) {
        const uint32_t *row = (const uint32_t *)((const uint8_t *)content->pixels + (size_t)reflect(y0 + y - cy, content->height) * content->stride);

        for (int x = 0; x < w; x++)
            mirror[(size_t)y * w + x] = row[reflect(x0 + x - cx, content->width)];
    }
    memcpy(blurred, mirror, (size_t)w * h * 4);
    blur(blurred, w, h, radius);

    float ramp = 3.0f * radius;
    for (int y = MAX(y0, (int)CGRectGetMinY(strip)); y < MIN(y1, (int)CGRectGetMaxY(strip)); y++) {
        uint32_t *row = (uint32_t *)((uint8_t *)out->pixels + (size_t)y * out->stride);

        for (int x = MAX(x0, (int)CGRectGetMinX(strip)); x < MIN(x1, (int)CGRectGetMaxX(strip)); x++) {
            float dx = fmaxf(fmaxf(cx - x, 0), x - (cx + content->width - 1));
            float dy = fmaxf(fmaxf(cy - y, 0), y - (cy + content->height - 1));
            float t = fminf(sqrtf(dx * dx + dy * dy) / ramp, 1.0f);
            size_t i = (size_t)(y - y0) * w + (x - x0);

            row[x] = mixPixel(mirror[i], blurred[i], t * t * (3 - 2 * t));
        }
    }
    free(mirror);
    free(blurred);
}

// a strip worked out on the GPU from the content's texture and drawn: into a window drawing on the GPU as a texture, read
// back for anything else. box and strip are the view's pixels from the top left, visible the strip on the device
static BOOL drawStripOnGPU(CGContextRef port, BOOL onGPU, unsigned content, int contentWidth, int contentHeight, CGRect inner,
                           CGRect device, const int box[4], const int strip[4], int radius, CGRect visible)
{
    unsigned texture = 0;
    int width = box[2] - box[0], height = box[3] - box[1];
    CGRect boxDevice = CGRectMake(device.origin.x + box[0], CGRectGetMaxY(device) - box[3], width, height);
    BOOL drawn = NO;

    if (!PDBackgroundExtensionGPU(content, contentWidth, contentHeight, (int)inner.origin.x, (int)inner.origin.y, box, strip, radius,
                                  &texture))
        return NO;
    CGContextSaveGState(port);
    CGContextSetCTM(port, CGAffineTransformIdentity);
    CGContextClipToRect(port, visible);
    // the strip replaces what is there, as the copy below does
    if (onGPU) {
        CGContextClearRect(port, visible);
        drawn = O2ContextDrawGLESTexture((O2ContextRef)port, texture, width, height, NSRectFromCGRect(boxDevice)) != 0;
    }
    if (!drawn) {
        PDOffscreen pixels;

        if (PDOffscreenTake(width, height, NO, &pixels)) {
            PDGlassBitmap bitmap = { pixels.bytes, width, height, (size_t)width * 4 };

            if (PDGlassReadGPU(texture, &bitmap, strip[0] - box[0], strip[1] - box[1], strip[2] - strip[0], strip[3] - strip[1])) {
                CGImageRef image = PDOffscreenCreateImage(&pixels);

                CGContextSetBlendMode(port, kCGBlendModeCopy);
                CGContextDrawImage(port, boxDevice, image);
                CGImageRelease(image);
                drawn = YES;
            }
            PDOffscreenGive(&pixels);
        }
    }
    CGContextRestoreGState(port);
    return drawn;
}

@implementation NSBackgroundExtensionView

- (instancetype)initWithFrame:(NSRect)frame
{
    if ((self = [super initWithFrame:frame]) == nil)
        return nil;
    _automaticallyPlacesContentView = YES;
    return self;
}

- (instancetype)initWithCoder:(NSCoder *)coder
{
    if ((self = [super initWithCoder:coder]) == nil)
        return nil;
    _automaticallyPlacesContentView = YES;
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
    if (view == _contentView)
        return;
    [_contentView removeFromSuperview];
    [_contentView release];
    _contentView = [view retain];
    if (view != nil)
        [self addSubview:view];
    [self _pdPlaceContentView];
    [self setNeedsDisplay:YES];
}

- (BOOL)automaticallyPlacesContentView
{
    return _automaticallyPlacesContentView;
}

- (void)setAutomaticallyPlacesContentView:(BOOL)flag
{
    if (flag == _automaticallyPlacesContentView)
        return;
    _automaticallyPlacesContentView = flag;
    [_contentView setAutoresizingMask:NSViewNotSizable];
    [self _pdPlaceContentView];
}

// the content fills the safe area, which a title bar, sidebar or accessory over this view takes from its bounds
- (void)_pdPlaceContentView
{
    if (_contentView == nil || !_automaticallyPlacesContentView)
        return;
    NSRect safe = [self safeAreaRect];

    if (!NSEqualRects([_contentView frame], safe)) {
        [_contentView setAutoresizingMask:NSViewNotSizable];
        [_contentView setFrame:safe];
        [self setNeedsDisplay:YES];
    }
}

- (void)resizeSubviewsWithOldSize:(NSSize)oldSize
{
    [super resizeSubviewsWithOldSize:oldSize];
    [self _pdPlaceContentView];
}

- (void)layout
{
    [super layout];
    [self _pdPlaceContentView];
}

- (void)viewWillDraw
{
    [self _pdPlaceContentView];
    [super viewWillDraw];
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
    [self _pdPlaceContentView];
}

- (void)displayRectIgnoringOpacity:(NSRect)rect
{
    // glass in front is drawn again once the extension is in place, not before
    PDSuspendBackdropUpdates();
    [super displayRectIgnoringOpacity:rect];
    rect = NSIntersectionRect(rect, [self visibleRect]);
    if (!NSIsEmptyRect(rect) && [self canDraw]) {
        [self lockFocus];
        [self _pdDrawOverSubviewsInRect:rect];
        [self unlockFocus];
        [[self window] flushWindow];
    }
    PDResumeBackdropUpdates();
}

// glass in front reads the extension too, drawn into its backdrop after the content
- (void)_pdDrawOverSubviewsInRect:(NSRect)rect
{
    NSRect bounds = [self bounds], content = NSIntersectionRect([_contentView frame], bounds);

    if (_contentView != nil && ![_contentView isHidden] && !NSIsEmptyRect(content) && !NSContainsRect(content, bounds))
        [self _pdDrawExtensionInRect:rect content:content];
}

- (void)_pdDrawExtensionInRect:(NSRect)dirty content:(NSRect)content
{
    CGContextRef port = [[NSGraphicsContext currentContext] graphicsPort];
    CGAffineTransform ctm = CGContextGetCTM(port);
    double scale = sqrt(fabs(ctm.a * ctm.d - ctm.b * ctm.c));
    CGRect device = CGRectIntegral(CGRectApplyAffineTransform(NSRectToCGRect([self bounds]), ctm));
    CGRect contentDevice = CGRectIntegral(CGRectApplyAffineTransform(NSRectToCGRect(content), ctm));
    size_t width = (size_t)device.size.width, height = (size_t)device.size.height;
    size_t cw = (size_t)contentDevice.size.width, ch = (size_t)contentDevice.size.height;
    // on the GPU where the window draws there, or where reading back from it is quick
    BOOL onGPU = [(id)port isKindOfClass:[O2Context_gles class]];
    BOOL wantsGPU = PDGlassGPUAvailable() && (onGPU || !O2GLESDeviceReadbackIsSlow(O2GLESDeviceShared()));
    PDOffscreen snapshot = { NULL, NULL, 0, 0, NO };
    CGColorSpaceRef space = NULL;
    CGContextRef output = NULL;
    unsigned source = 0;
    BOOL synchronized = NO;

    if (!(scale > 0) || width == 0 || height == 0 || cw == 0 || ch == 0 || !PDOffscreenTake((int)cw, (int)ch, wantsGPU, &snapshot))
        return;
    CGContextScaleCTM(snapshot.context, cw / NSWidth(content), ch / NSHeight(content));
    [_contentView displayRectIgnoringOpacity:[_contentView bounds]
                                   inContext:[NSGraphicsContext graphicsContextWithGraphicsPort:snapshot.context flipped:NO]];
    if (wantsGPU)
        source = PDOffscreenTexture(&snapshot);

    PDImage image = { snapshot.bytes, (int)cw, (int)ch, cw * 4 };
    PDImage out = { NULL, (int)width, (int)height, width * 4 };
    // pixels from the bitmap's top left: the content, and the four strips round it, the top and bottom ones full width
    CGRect inner = CGRectMake(contentDevice.origin.x - device.origin.x, CGRectGetMaxY(device) - CGRectGetMaxY(contentDevice), cw, ch);
    CGRect strips[4] = {
        CGRectMake(0, 0, width, inner.origin.y),
        CGRectMake(0, CGRectGetMaxY(inner), width, height - CGRectGetMaxY(inner)),
        CGRectMake(0, inner.origin.y, inner.origin.x, ch),
        CGRectMake(CGRectGetMaxX(inner), inner.origin.y, width - CGRectGetMaxX(inner), ch),
    };
    CGRect clips[4];
    int clipCount = 0, radius = MAX(1, (int)lrint(PDExtensionBlurRadius * scale)), margin = 3 * radius + 1;
    CGRect dirtyDevice = CGRectIntegral(CGRectApplyAffineTransform(NSRectToCGRect(dirty), ctm));

    for (int i = 0; i < 4; i++) {
        CGRect s = strips[i];
        CGRect onDevice = CGRectMake(device.origin.x + s.origin.x, CGRectGetMaxY(device) - CGRectGetMaxY(s), s.size.width, s.size.height);
        CGRect visible = CGRectIntersection(onDevice, dirtyDevice);

        if (CGRectIsEmpty(s) || CGRectIsEmpty(visible))
            continue;
        // only the part of the strip being drawn is worked out, with the blur's reach round it
        CGRect work = CGRectMake(visible.origin.x - device.origin.x, CGRectGetMaxY(device) - CGRectGetMaxY(visible), visible.size.width,
                                 visible.size.height);
        int strip[4] = { (int)CGRectGetMinX(work), (int)CGRectGetMinY(work), (int)CGRectGetMaxX(work), (int)CGRectGetMaxY(work) };
        int box[4] = { MAX(0, strip[0] - margin), MAX(0, strip[1] - margin), MIN((int)width, strip[2] + margin),
                       MIN((int)height, strip[3] + margin) };

        if (source != 0 && drawStripOnGPU(port, onGPU, source, (int)cw, (int)ch, inner, device, box, strip, radius, visible))
            continue;
        if (!synchronized) {
            PDOffscreenSynchronize(&snapshot);
            synchronized = YES;
        }
        if (output == NULL) {
            space = CGColorSpaceCreateDeviceRGB();
            output = CGBitmapContextCreate(NULL, width, height, 8, width * 4, space, kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Host);
            if (output == NULL || (out.pixels = CGBitmapContextGetData(output)) == NULL)
                break;
            out.stride = CGBitmapContextGetBytesPerRow(output);
        }
        fillStrip(&out, &image, inner, work, radius);
        clips[clipCount++] = visible;
    }
    if (clipCount > 0 && out.pixels != NULL) {
        CGImageRef result = CGBitmapContextCreateImage(output);

        CGContextSaveGState(port);
        CGContextSetCTM(port, CGAffineTransformIdentity);
        CGContextClipToRects(port, clips, clipCount);
        CGContextSetBlendMode(port, kCGBlendModeCopy);
        CGContextDrawImage(port, device, result);
        CGContextRestoreGState(port);
        CGImageRelease(result);
    }
    CGContextRelease(output);
    CGColorSpaceRelease(space);
    PDOffscreenGive(&snapshot);
}

- (NSRect)_pdBackdropWindowRect
{
    return [self convertRect:[self bounds] toView:nil];
}

// the extension is made from the content: whatever the content draws on its own is carried out to the edges
- (BOOL)_pdNeedsRedisplayAfterView:(NSView *)drawn drewWindowRect:(NSRect)rect
{
    (void)rect;
    if (_contentView == nil || NSContainsRect([_contentView frame], [self bounds]))
        return NO;
    return drawn == _contentView || [drawn isDescendantOf:_contentView];
}

- (BOOL)_pdCoversView:(NSView *)view
{
    (void)view;
    return NO;
}

@end
