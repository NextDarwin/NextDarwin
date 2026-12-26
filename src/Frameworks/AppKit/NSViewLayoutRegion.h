// NSViewLayoutRegion.h - the safe area and margins of a view as layout regions, clear of the window's rounded corners
// Copyright (c) 2026 The NextDarwin Project, SPDX-License-Identifier: MPL-2.0 OR BSD-2-Clause

#import <Foundation/Foundation.h>
#import <AppKit/NSView.h>
#import <AppKit/NSLayoutGuide.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, NSViewLayoutRegionAdaptivityAxis) {
    NSViewLayoutRegionAdaptivityAxisNone,
    NSViewLayoutRegionAdaptivityAxisHorizontal,
    NSViewLayoutRegionAdaptivityAxisVertical,
} NS_REFINED_FOR_SWIFT;

NS_REFINED_FOR_SWIFT
@interface NSViewLayoutRegion : NSObject {
    NSInteger _kind;
    NSViewLayoutRegionAdaptivityAxis _adaptivityAxis;
}

+ (NSViewLayoutRegion *)safeAreaLayoutRegionWithCornerAdaptation:(NSViewLayoutRegionAdaptivityAxis)adaptivityAxis;
+ (NSViewLayoutRegion *)marginsLayoutRegionWithCornerAdaptation:(NSViewLayoutRegionAdaptivityAxis)adaptivityAxis;

+ (instancetype)new NS_UNAVAILABLE;
- (instancetype)init NS_UNAVAILABLE;

@end

@interface NSView (LayoutRegions)
- (NSLayoutGuide *)layoutGuideForLayoutRegion:(NSViewLayoutRegion *)layoutRegion NS_REFINED_FOR_SWIFT;
- (NSEdgeInsets)edgeInsetsForLayoutRegion:(NSViewLayoutRegion *)layoutRegion NS_REFINED_FOR_SWIFT;
- (NSRect)rectForLayoutRegion:(NSViewLayoutRegion *)layoutRegion NS_REFINED_FOR_SWIFT;
@end

NS_ASSUME_NONNULL_END
