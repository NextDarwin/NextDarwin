// NSView-Private.h - what views drawing a material from the views behind them need of NSView's display
// Copyright (c) 2026 The NextDarwin Project, SPDX-License-Identifier: MPL-2.0 OR BSD-2-Clause

#import <AppKit/NSView.h>
#import <AppKit/NSModernAppKit.h>
#import <CoreGraphics/CGAffineTransform.h>
#import <CoreGraphics/CGContext.h>
#import <CoreGraphics/CGImage.h>

@class NSGraphicsContext;

@interface NSView (PDBackdrop)
- (CGAffineTransform)transformToWindow;
// the rect a view draws in, its bounds unless it draws past them as glass draws its shadow
- (NSRect)_pdDrawingBounds;
// the part of the drawing bounds its ancestors leave visible
- (NSRect)_pdVisibleDrawingRect;
// the subviews back to front as they are drawn, which a split view's floating sidebar reorders
- (NSEnumerator *)_subviewsInDisplayOrderEnumerator;
- (NSArray *)_pdSubviewsInDisplayOrder;
// drawn after the subviews when the view is drawn as a backdrop, by a view that draws over its subviews
- (void)_pdDrawOverSubviewsInRect:(NSRect)rect;
// insets a container adds to a view's safe area for what it lays over the view, a floating sidebar or accessories
- (NSEdgeInsets)_pdSafeAreaInsetAdjustment;
- (void)_pdSetSafeAreaInsetAdjustment:(NSEdgeInsets)insets;
@end

// draws into context what lies behind target within windowRect, base taking window coordinates to the context's device
// space; with includeTarget the target and its subviews are drawn too, a view excluded says YES for is left out with its subviews
void PDDrawBackdrop(NSView *target, NSRect windowRect, CGAffineTransform base, NSGraphicsContext *context, BOOL includeTarget,
                    BOOL (^excluded)(NSView *view));

// a view that draws from what is behind it, redrawn when something behind it is
void PDRegisterBackdropView(NSView *view, NSWindow *window);
void PDUnregisterBackdropView(NSView *view, NSWindow *window);

// drawn has just drawn windowRect into its window's backing store: the backdrop views in front of it are drawn again there
void PDBackdropDidChange(NSView *drawn, NSRect windowRect);
// while suspended, a view's drawing leaves the backdrop views to whoever suspended it
void PDSuspendBackdropUpdates(void);
void PDResumeBackdropUpdates(void);

// whether a backdrop view in front of view covers part of it, so its pixels cannot be moved by copying
BOOL PDBackdropViewsCover(NSView *view);

// glass in rect of a view focused now, as a control draws its glass bezel: tinted toward tint, Clear glass with clear
void PDDrawGlass(NSView *view, NSRect rect, CGFloat cornerRadius, NSColor *tint, BOOL clear, NSRect dirty);

// an offscreen surface views are drawn into for the glass's backdrop and the background extension's content: on the GPU
// where the glass is drawn there, its pixels then a texture of the device too. A few are kept, each for the next use of
// its size; the context comes cleared, and what its user does to its graphics state is undone when it is given back
typedef struct {
    CGContextRef context;
    void *bytes;
    int width, height;
    BOOL gpu;
} PDOffscreen;

BOOL PDOffscreenTake(int width, int height, BOOL gpu, PDOffscreen *out);
void PDOffscreenGive(PDOffscreen *offscreen);
// the pixels as a texture of the GPU device, 0 for a surface in memory alone
unsigned PDOffscreenTexture(PDOffscreen *offscreen);
// the pixels in memory, what the GPU drew read back first
void PDOffscreenSynchronize(PDOffscreen *offscreen);
// an image of the pixels in memory, to be drawn before the surface is given back
CGImageRef PDOffscreenCreateImage(PDOffscreen *offscreen);
