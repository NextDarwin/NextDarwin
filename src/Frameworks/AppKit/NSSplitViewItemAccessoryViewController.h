// NSSplitViewItemAccessoryViewController.h - a view along the top or bottom of a split view item, above its content
// Copyright (c) 2026 The NextDarwin Project, SPDX-License-Identifier: MPL-2.0 OR BSD-2-Clause

#import <AppKit/NSViewController.h>
#import <AppKit/NSAnimation.h>

@class NSSplitViewItem, NSDictionary;

NS_ASSUME_NONNULL_BEGIN

@interface NSSplitViewItemAccessoryViewController : NSViewController <NSAnimatablePropertyContainer> {
    BOOL _hidden;
    BOOL _automaticallyAppliesContentInsets;
    NSSplitViewItem *_splitViewItem;
    NSDictionary *_animations;
    CGFloat _revealFraction;
}

// collapses the accessory to no height without taking it out of the window, through the animator to animate it
@property(getter=isHidden) BOOL hidden;

// whether the standard insets are put round the view, YES by default
@property BOOL automaticallyAppliesContentInsets;

- (void)viewWillAppear NS_REQUIRES_SUPER;
- (void)viewDidAppear NS_REQUIRES_SUPER;
- (void)viewWillDisappear NS_REQUIRES_SUPER;
- (void)viewDidDisappear NS_REQUIRES_SUPER;

@end

NS_ASSUME_NONNULL_END
