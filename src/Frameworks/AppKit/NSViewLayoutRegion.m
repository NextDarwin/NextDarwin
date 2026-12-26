// NSViewLayoutRegion.m - the safe area and margins of a view as layout regions, clear of the window's rounded corners
// Copyright (c) 2026 The NextDarwin Project, SPDX-License-Identifier: MPL-2.0 OR BSD-2-Clause

#import <AppKit/NSViewLayoutRegion.h>
#import <AppKit/NSWindow.h>
#import <AppKit/NSWindow-Private.h>
#import <AppKit/NSModernAppKit.h>
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#include <math.h>

enum {
    PDLayoutRegionSafeArea,
    PDLayoutRegionMargins,
};

// the standard spacing to the edge of a window's content, what the visual format's |-[view]-| leaves
static const CGFloat PDLayoutRegionMargin = 20;

@interface NSLayoutGuide (PDLayout)
- (BOOL)_pdIsFixed;
@end

@interface NSViewLayoutRegion (PDRegion)
- (instancetype)_initWithKind:(NSInteger)kind adaptivityAxis:(NSViewLayoutRegionAdaptivityAxis)axis;
- (NSInteger)_kind;
- (NSViewLayoutRegionAdaptivityAxis)_adaptivityAxis;
@end

@implementation NSViewLayoutRegion

- (instancetype)_initWithKind:(NSInteger)kind adaptivityAxis:(NSViewLayoutRegionAdaptivityAxis)axis
{
    if ((self = [super init]) == nil)
        return nil;
    _kind = kind;
    _adaptivityAxis = axis;
    return self;
}

+ (NSViewLayoutRegion *)safeAreaLayoutRegionWithCornerAdaptation:(NSViewLayoutRegionAdaptivityAxis)adaptivityAxis
{
    return [[[self alloc] _initWithKind:PDLayoutRegionSafeArea adaptivityAxis:adaptivityAxis] autorelease];
}

+ (NSViewLayoutRegion *)marginsLayoutRegionWithCornerAdaptation:(NSViewLayoutRegionAdaptivityAxis)adaptivityAxis
{
    return [[[self alloc] _initWithKind:PDLayoutRegionMargins adaptivityAxis:adaptivityAxis] autorelease];
}

- (NSInteger)_kind
{
    return _kind;
}

- (NSViewLayoutRegionAdaptivityAxis)_adaptivityAxis
{
    return _adaptivityAxis;
}

- (BOOL)isEqual:(id)other
{
    return [other isKindOfClass:[NSViewLayoutRegion class]] && [other _kind] == _kind && [other _adaptivityAxis] == _adaptivityAxis;
}

- (NSUInteger)hash
{
    return (NSUInteger)(_kind * 4 + _adaptivityAxis);
}

- (NSString *)description
{
    static NSString *const axes[] = { @"none", @"horizontal", @"vertical" };

    return [NSString stringWithFormat:@"<%@: %p %@, corner adaptation %@>", [self class], self,
                                      _kind == PDLayoutRegionMargins ? @"margins" : @"safe area",
                                      (_adaptivityAxis >= 0 && _adaptivityAxis <= 2) ? axes[_adaptivityAxis] : @"?"];
}

@end

// the guide a view hands out for a region, whose frame is the region's rect whenever it is asked
@interface _NSViewLayoutRegionGuide : NSLayoutGuide {
    NSViewLayoutRegion *_region;
}
@end

@implementation _NSViewLayoutRegionGuide

- (instancetype)_initWithRegion:(NSViewLayoutRegion *)region
{
    if ((self = [super init]) == nil)
        return nil;
    _region = [region retain];
    return self;
}

- (void)dealloc
{
    [_region release];
    [super dealloc];
}

- (NSRect)frame
{
    NSView *view = [self owningView];

    return view != nil ? [view rectForLayoutRegion:_region] : NSZeroRect;
}

- (BOOL)_pdIsFixed
{
    return YES;
}

@end

// how far in from a window corner a point can sit along one axis while the other axis is dy in: on the corner's arc
static CGFloat clearance(CGFloat radius, CGFloat dy)
{
    if (dy >= radius)
        return 0;
    dy = MAX(dy, 0);
    return radius - sqrt(MAX(0, radius * radius - (radius - dy) * (radius - dy)));
}

// the rect, in the view's coordinates, moved in along the axis until none of its corners falls outside a window corner
static NSRect adaptToCorners(NSView *view, NSRect rect, NSViewLayoutRegionAdaptivityAxis axis)
{
    NSWindow *window = [view window];
    CGFloat radius = window != nil ? [window _cornerRadius] : 0;

    if (axis == NSViewLayoutRegionAdaptivityAxisNone || radius <= 0 || NSIsEmptyRect(rect))
        return rect;
    NSRect r = [view convertRect:rect toView:nil];
    NSSize size = [window frame].size;
    CGFloat left = NSMinX(r), right = size.width - NSMaxX(r), bottom = NSMinY(r), top = size.height - NSMaxY(r);

    if (axis == NSViewLayoutRegionAdaptivityAxisHorizontal) {
        CGFloat l = MAX(clearance(radius, bottom), clearance(radius, top));
        CGFloat rr = MAX(clearance(radius, bottom), clearance(radius, top));

        left = MAX(left, l);
        right = MAX(right, rr);
    } else {
        CGFloat b = MAX(clearance(radius, left), clearance(radius, right));
        CGFloat t = MAX(clearance(radius, left), clearance(radius, right));

        bottom = MAX(bottom, b);
        top = MAX(top, t);
    }
    r = NSMakeRect(left, bottom, MAX(0, size.width - right - left), MAX(0, size.height - top - bottom));
    return [view convertRect:r fromView:nil];
}

static NSEdgeInsets insetsOfRect(NSView *view, NSRect rect)
{
    NSRect bounds = [view bounds];
    NSEdgeInsets insets;

    insets.left = NSMinX(rect) - NSMinX(bounds);
    insets.right = NSMaxX(bounds) - NSMaxX(rect);
    if ([view isFlipped]) {
        insets.top = NSMinY(rect) - NSMinY(bounds);
        insets.bottom = NSMaxY(bounds) - NSMaxY(rect);
    } else {
        insets.top = NSMaxY(bounds) - NSMaxY(rect);
        insets.bottom = NSMinY(rect) - NSMinY(bounds);
    }
    return insets;
}

static char PDRegionGuidesKey;

@implementation NSView (LayoutRegions)

- (NSRect)rectForLayoutRegion:(NSViewLayoutRegion *)region
{
    NSRect rect = [self safeAreaRect];

    if ([region _kind] == PDLayoutRegionMargins) {
        CGFloat dx = MIN(PDLayoutRegionMargin, NSWidth(rect) / 2), dy = MIN(PDLayoutRegionMargin, NSHeight(rect) / 2);

        rect = NSInsetRect(rect, dx, dy);
    }
    return adaptToCorners(self, rect, [region _adaptivityAxis]);
}

- (NSEdgeInsets)edgeInsetsForLayoutRegion:(NSViewLayoutRegion *)region
{
    return insetsOfRect(self, [self rectForLayoutRegion:region]);
}

- (NSLayoutGuide *)layoutGuideForLayoutRegion:(NSViewLayoutRegion *)region
{
    NSMutableDictionary *guides = objc_getAssociatedObject(self, &PDRegionGuidesKey);
    NSNumber *key = [NSNumber numberWithUnsignedInteger:[region hash]];
    NSLayoutGuide *guide;

    if (guides == nil) {
        guides = [NSMutableDictionary dictionary];
        objc_setAssociatedObject(self, &PDRegionGuidesKey, guides, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    guide = [guides objectForKey:key];
    if (guide == nil) {
        guide = [[[_NSViewLayoutRegionGuide alloc] _initWithRegion:region] autorelease];
        [guide setIdentifier:[region _kind] == PDLayoutRegionMargins ? @"NSViewLayoutMarginsGuide" : @"NSViewSafeAreaLayoutGuide"];
        [guides setObject:guide forKey:key];
        [self addLayoutGuide:guide];
    }
    return guide;
}

@end
