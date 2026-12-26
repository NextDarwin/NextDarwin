// NSSplitViewItemAccessoryViewController.m - a view along the top or bottom of a split view item, above its content
// Copyright (c) 2026 The NextDarwin Project, SPDX-License-Identifier: MPL-2.0 OR BSD-2-Clause

#import <AppKit/NSSplitViewItemAccessoryViewController.h>
#import <AppKit/NSSplitViewController.h>
#import <AppKit/NSTitlebarAccessoryViewController.h>
#import <AppKit/PDAnimator.h>
#import <Foundation/Foundation.h>

@interface NSSplitViewItem (PDAccessories)
- (void)_pdAccessoryWillLeave:(NSSplitViewItemAccessoryViewController *)accessory;
- (void)_pdAccessoriesDidChange;
@end

@interface NSSplitViewItemAccessoryViewController (PDAccessories)
- (void)_pdSetSplitViewItem:(NSSplitViewItem *)item;
@end

@implementation NSSplitViewItemAccessoryViewController

- (instancetype)initWithNibName:(NSString *)name bundle:(NSBundle *)bundle
{
    if ((self = [super initWithNibName:name bundle:bundle]) == nil)
        return nil;
    _automaticallyAppliesContentInsets = YES;
    _revealFraction = 1;
    return self;
}

- (instancetype)initWithCoder:(NSCoder *)coder
{
    if ((self = [super initWithCoder:coder]) == nil)
        return nil;
    _automaticallyAppliesContentInsets = YES;
    _revealFraction = 1;
    return self;
}

- (void)dealloc
{
    [_animations release];
    [super dealloc];
}

- (BOOL)isHidden
{
    return _hidden;
}

// set directly, the accessory is shown or hidden at once, ending any animation of it
- (void)setHidden:(BOOL)hidden
{
    hidden = hidden ? YES : NO;
    if (hidden == _hidden && !PDAnimatorIsAnimating(self, @"_pdRevealFraction"))
        return;
    PDAnimatorStop(self, @"_pdRevealFraction");
    _hidden = hidden;
    _revealFraction = hidden ? 0 : 1;
    [_splitViewItem _pdAccessoriesDidChange];
}

// how much of its height the accessory takes, between 0 hidden and 1 shown
- (CGFloat)_pdRevealFraction
{
    return _revealFraction;
}

- (void)_pdSetRevealFraction:(CGFloat)fraction
{
    _revealFraction = fraction;
    [_splitViewItem _pdAccessoriesDidChange];
}

// hidden through the animator, the accessory slides under its edge as the content takes its room
- (BOOL)_pdAnimateValue:(id)value forKey:(NSString *)key animation:(CAAnimation *)animation
{
    BOOL hidden = [value boolValue];

    if (![key isEqualToString:@"hidden"] || _splitViewItem == nil || [[self view] window] == nil)
        return NO;
    _hidden = hidden;
    PDAnimatorAnimate(self, @"_pdRevealFraction", @selector(_pdSetRevealFraction:), PDAnimatedFloatValue(_revealFraction),
                      PDAnimatedFloatValue(hidden ? 0 : 1), animation, nil);
    return YES;
}

- (BOOL)automaticallyAppliesContentInsets
{
    return _automaticallyAppliesContentInsets;
}

- (void)setAutomaticallyAppliesContentInsets:(BOOL)flag
{
    if (flag == _automaticallyAppliesContentInsets)
        return;
    _automaticallyAppliesContentInsets = flag;
    [_splitViewItem _pdAccessoriesDidChange];
}

- (void)viewWillAppear
{
    [super viewWillAppear];
}

- (void)viewDidAppear
{
    [super viewDidAppear];
}

- (void)viewWillDisappear
{
    [super viewWillDisappear];
}

- (void)viewDidDisappear
{
    [super viewDidDisappear];
}

- (void)_pdSetSplitViewItem:(NSSplitViewItem *)item
{
    _splitViewItem = item;
}

// leaving its parent takes it out of the split view item too, as removing it from the item does
- (void)removeFromParentViewController
{
    NSSplitViewItem *item = _splitViewItem;

    _splitViewItem = nil;
    [item _pdAccessoryWillLeave:self];
    [super removeFromParentViewController];
}

- (id)animator
{
    return PDAnimatorProxyForObject(self);
}

+ (id)defaultAnimationForKey:(NSString *)key
{
    return [key isEqualToString:@"hidden"] ? PDAnimatorDefaultAnimation() : nil;
}

- (NSDictionary *)animations
{
    return _animations;
}

- (void)setAnimations:(NSDictionary *)animations
{
    animations = [animations copy];
    [_animations release];
    _animations = animations;
}

- (id)animationForKey:(NSString *)key
{
    id animation = [_animations objectForKey:key];

    if (animation == nil)
        animation = [[self class] defaultAnimationForKey:key];
    return animation == [NSNull null] ? nil : animation;
}

@end
