// PDControlDrawing.h - draws the macOS 15 look of the standard controls with CoreGraphics paths
// Copyright (c) 2026 The PureDarwin Project, SPDX-License-Identifier: MPL-2.0 OR BSD-2-Clause
// Copyright (c) 2026 The NextDarwin Project

#import <AppKit/NSGraphics.h>
#import <AppKit/NSCell.h>

@class NSView, NSColor;

// every rect is in the current context's space, flipped says whether y grows downwards there
typedef struct {
   BOOL flipped;
   BOOL dark;
   BOOL active;
} PDDrawContext;

PDDrawContext PDCurrentDrawContext(NSView *controlView);

// the macOS 26 design is the app's unless it was linked on an earlier SDK or its Info.plist sets UIDesignRequiresCompatibility
BOOL PDUsesLiquidGlassDesign(void);
// controls in the view take the macOS 15 metrics: the app keeps the earlier design, or the view or an ancestor prefers compact metrics
BOOL PDUsesCompactControlMetrics(NSView *view);
BOOL PDContextIsFlipped(void);

// a rect of the given height placed at offset dy from the visual top of frame
NSRect PDRectFromTop(NSRect frame, BOOL flipped, CGFloat dy, CGFloat height);

NSColor *PDAccentColor(PDDrawContext c);

// how a bezel takes the accent colour, as a control's NSTintProminence resolves
typedef enum {
   PDTintNone,
   PDTintPrimary,
   PDTintSecondary,
} PDTint;

// the 22 row push button bezel, top is its visual top edge
void PDDrawPushBezel(PDDrawContext c, NSRect bezel, BOOL defaulted, BOOL pressed, BOOL enabled);
// the push button bezel with the corners of a border shape, primary as the default button, secondary washed with the accent
void PDDrawPushBezelShaped(PDDrawContext c, NSRect bezel, CGFloat radius, PDTint tint, BOOL pressed, BOOL enabled);
// the corner radius of a bezel of the given height for an NSControlBorderShape at a control size
CGFloat PDBorderRadius(NSInteger shape, NSControlSize size, CGFloat height, BOOL compact);
void PDDrawSquareBezel(PDDrawContext c, NSRect bezel, BOOL pressed, BOOL enabled);

void PDDrawCheckBox(PDDrawContext c, NSRect box, NSControlStateValue state, BOOL enabled, BOOL pressed);
void PDDrawRadioButton(PDDrawContext c, NSRect box, BOOL on, BOOL enabled, BOOL pressed);

// the accent box with the up and down chevrons on a popup, or the single down chevron on a combo box
void PDDrawArrowBox(PDDrawContext c, NSRect box, BOOL upAndDown, BOOL enabled);

void PDDrawTextFieldBezel(PDDrawContext c, NSRect frame, NSColor *background, CGFloat radius);
void PDDrawSearchGlass(PDDrawContext c, NSRect rect, BOOL enabled);
void PDDrawCancelButton(PDDrawContext c, NSRect rect);

void PDDrawProgressBar(PDDrawContext c, NSRect frame, double fraction, BOOL indeterminate, double phase);
void PDDrawSliderTrack(PDDrawContext c, NSRect track, BOOL vertical, CGFloat fillTo, BOOL enabled);
void PDDrawSliderTrackRange(PDDrawContext c, NSRect track, BOOL vertical, CGFloat from, CGFloat to, PDTint tint, BOOL enabled);
void PDDrawSliderKnob(PDDrawContext c, NSRect knob, BOOL enabled, BOOL pressed);
void PDDrawStepper(PDDrawContext c, NSRect frame, BOOL enabled, BOOL upPressed, BOOL downPressed);
void PDDrawSegmentTrack(PDDrawContext c, NSRect track);
void PDDrawSegmentSelection(PDDrawContext c, NSRect segment);
void PDDrawSegmentTrackShaped(PDDrawContext c, NSRect track, CGFloat radius);
void PDDrawSegmentSelectionShaped(PDDrawContext c, NSRect segment, CGFloat radius);
void PDDrawSegmentDivider(PDDrawContext c, NSRect track, CGFloat x);
void PDDrawBoxFill(PDDrawContext c, NSRect box);
void PDDrawFocusRing(PDDrawContext c, NSRect frame, CGFloat radius);

// rect methods ask PDLayoutFlipped, a draw brackets itself in PDBeginCellDrawing and PDEndCellDrawing
BOOL PDLayoutFlipped(NSView *view);
int PDBeginCellDrawing(void);
void PDEndCellDrawing(int saved);

// the remaining bezel styles, numbered as NSBezelStyle, the inline style is 15
NSRect PDBezelStyleBody(PDDrawContext c, NSRect frame, NSUInteger style);
void PDDrawBezelStyle(PDDrawContext c, NSRect frame, NSUInteger style, BOOL on, BOOL pressed, BOOL enabled);
void PDDrawDisclosure(PDDrawContext c, NSRect frame, BOOL open, BOOL enabled);
NSRect PDDrawHelpButton(PDDrawContext c, NSRect frame, BOOL pressed);
void PDDrawTableHeader(PDDrawContext c, NSRect frame, BOOL highlighted);
BOOL PDDrawSegmentAccent(PDDrawContext c, NSRect segment, BOOL enabled);

// tracing for PD_APPKIT_TRACE=1, PD_TRACE costs one cached check when off
BOOL PDTraceOn(void);
void PDTrace(NSString *format, ...);
NSString *PDTraceAppearance(NSView *view);
#define PD_TRACE(...) do { if(PDTraceOn()) PDTrace(__VA_ARGS__); } while(0)
