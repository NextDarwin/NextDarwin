// NSSplitViewController.m - a split view whose panes are view controllers
// Copyright (c) 2026 The PureDarwin Project, SPDX-License-Identifier: MPL-2.0 OR BSD-2-Clause
// Copyright (c) 2026 The NextDarwin Project

// Panes are added to the split view as their controllers' views. An item with accessories, a sidebar or inspector
// floating as glass, or content running under one is put in a wrapper view that lays those out round the controller's view.
#import <AppKit/NSSplitViewController.h>
#import <AppKit/NSSplitViewItemAccessoryViewController.h>
#import <AppKit/NSTitlebarAccessoryViewController.h>
#import <AppKit/NSSplitView.h>
#import <AppKit/NSGlassEffectView.h>
#import <AppKit/NSColor.h>
#import <AppKit/NSGraphics.h>
#import <AppKit/NSWindow.h>
#import <AppKit/NSWindow-Private.h>
#import <AppKit/NSView-Private.h>
#import <AppKit/NSModernAppKit.h>
#import <AppKit/PDControlDrawing.h>
#import <AppKit/PDAnimator.h>
#import <Foundation/Foundation.h>
#import <objc/runtime.h>

// a floating sidebar's glass keeps this far from the window's edges, its corners concentric with the window's
static const CGFloat PDSidebarInset = 8;
static const CGFloat PDSidebarMinimumCornerRadius = 10;
// the insets put round an accessory that asks for the standard ones
static const CGFloat PDAccessoryInsetX = 12, PDAccessoryInsetY = 6;

@interface NSSplitView (PDOverlay)
- (void)_pdSetOverlaidSubviews:(NSArray *)views;
- (void)_pdSetLaidOutFrame:(NSRect)frame ofSubview:(NSView *)view;
- (void)_pdClearLaidOutFrameOfSubview:(NSView *)view;
@end

@interface NSSplitViewItemAccessoryViewController (PDAccessories)
- (void)_pdSetSplitViewItem:(NSSplitViewItem *)item;
- (CGFloat)_pdRevealFraction;
@end

@interface NSSplitViewItem (PDPane)
- (NSView *)_pdPaneView;
- (BOOL)_pdFloats;
- (void)_pdSetSplitViewController:(NSSplitViewController *)controller;
- (void)_pdUpdatePane;
- (void)_pdAccessoriesDidChange;
- (void)_pdAccessoryWillLeave:(NSSplitViewItemAccessoryViewController *)accessory;
- (void)_pdSetCollapsedState:(BOOL)collapsed;
@end

@interface NSSplitViewController (PDLayoutAnimation)
- (BOOL)_pdAnimateItem:(NSSplitViewItem *)item collapsed:(BOOL)collapsed animation:(CAAnimation *)animation;
- (void)_pdSettleLayoutAnimation;
@end

// what an accessory sits in: as wide as the content it lies over, with the opaque edge that keeps it legible when the
// content scrolls under it, unless it is on glass
@interface _NSSplitViewItemAccessorySlot : NSView {
    BOOL _onGlass;
}
@end

@implementation _NSSplitViewItemAccessorySlot

- (void)_pdSetOnGlass:(BOOL)flag
{
    _onGlass = flag;
}

- (BOOL)isOpaque
{
    return !_onGlass;
}

- (void)drawRect:(NSRect)rect
{
    if (_onGlass)
        return;
    [[NSColor windowBackgroundColor] set];
    NSRectFill(rect);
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

- (NSRect)_pdBackdropWindowRect
{
    return [self convertRect:[self bounds] toView:nil];
}

// the content scrolling under it draws over it, so it is drawn again after
- (BOOL)_pdNeedsRedisplayAfterView:(NSView *)drawn drewWindowRect:(NSRect)rect
{
    if (_onGlass || [self isHidden] || drawn == self || [drawn isDescendantOf:self] || [self isDescendantOf:drawn])
        return NO;
    if (!NSIntersectsRect(rect, [self _pdBackdropWindowRect]))
        return NO;
    for (NSView *v = drawn; v != nil; v = [v superview])
        if ([v superview] == [self superview])
            return [[[self superview] subviews] indexOfObjectIdenticalTo:self] > [[[self superview] subviews] indexOfObjectIdenticalTo:v];
    return NO;
}

- (BOOL)_pdCoversView:(NSView *)view
{
    return !_onGlass && ![self isHidden] && [view isDescendantOf:[self superview]] && ![view isDescendantOf:self] &&
           NSIntersectsRect([self _pdBackdropWindowRect], [view convertRect:[view visibleRect] toView:nil]);
}

@end

// the pane an item gets in the split view when its controller's view is not all there is to it
@interface _NSSplitViewItemViewWrapper : NSView {
    NSSplitViewItem *_item;
    NSGlassEffectView *_glass;
    NSView *_container;
    NSMutableDictionary *_slots;
    CGFloat _overlapLeft, _overlapRight;
    CGFloat _slideExtent;
    BOOL _slideLeading, _slideVertical;
}
@end

@implementation _NSSplitViewItemViewWrapper

- (instancetype)_initWithItem:(NSSplitViewItem *)item
{
    if ((self = [super initWithFrame:[[[item viewController] view] frame]]) == nil)
        return nil;
    _item = item;
    _slots = [[NSMutableDictionary alloc] init];
    _container = [[NSView alloc] initWithFrame:[self bounds]];
    if ([item _pdFloats]) {
        _glass = [[NSGlassEffectView alloc] initWithFrame:[self bounds]];
        [_glass setContentView:_container];
        [self addSubview:_glass];
    } else {
        [self addSubview:_container];
    }
    [self setAutoresizingMask:[[[item viewController] view] autoresizingMask]];
    return self;
}

// the controller's view moves in once the wrapper has taken its place in the split view
- (void)_pdAdoptContent
{
    NSView *content = [self _pdContentView];

    if ([content superview] != _container) {
        [content removeFromSuperview];
        [_container addSubview:content positioned:NSWindowBelow relativeTo:nil];
    }
}

- (void)dealloc
{
    [_glass release];
    [_container release];
    [_slots release];
    [super dealloc];
}

- (BOOL)isOpaque
{
    return NO;
}

- (NSView *)_pdContentView
{
    return [[_item viewController] view];
}

- (void)_pdSetOverlapLeft:(CGFloat)left right:(CGFloat)right
{
    if (left == _overlapLeft && right == _overlapRight)
        return;
    _overlapLeft = left;
    _overlapRight = right;
    [self _pdLayout];
}

// while the pane collapses or expands its content keeps its full thickness and slides, held against the pane's inner
// edge, the one that moves
- (void)_pdSetSlideExtent:(CGFloat)extent leading:(BOOL)leading vertical:(BOOL)vertical
{
    if (extent == _slideExtent && leading == _slideLeading && vertical == _slideVertical)
        return;
    _slideExtent = extent;
    _slideLeading = leading;
    _slideVertical = vertical;
    [self _pdLayout];
}

- (BOOL)_pdIsSliding
{
    return _slideExtent > 0;
}

// the split view is flipped and the wrapper not, so a leading pane of a horizontal split view is the top one, whose
// inner edge is its bottom
- (NSRect)_pdLayoutArea
{
    NSRect bounds = [self bounds], area = bounds;

    if (_slideExtent <= 0)
        return bounds;
    if (_slideVertical) {
        area.size.width = _slideExtent;
        area.origin.x = _slideLeading ? NSMaxX(bounds) - _slideExtent : NSMinX(bounds);
    } else {
        area.size.height = _slideExtent;
        area.origin.y = _slideLeading ? NSMinY(bounds) : NSMaxY(bounds) - _slideExtent;
    }
    return area;
}

- (_NSSplitViewItemAccessorySlot *)_pdSlotFor:(NSSplitViewItemAccessoryViewController *)accessory create:(BOOL)create
{
    NSValue *key = [NSValue valueWithNonretainedObject:accessory];
    _NSSplitViewItemAccessorySlot *slot = [_slots objectForKey:key];

    if (slot == nil && create) {
        slot = [[[_NSSplitViewItemAccessorySlot alloc] initWithFrame:NSZeroRect] autorelease];
        [slot _pdSetOnGlass:_glass != nil];
        [slot addSubview:[accessory view]];
        [_container addSubview:slot];
        [_slots setObject:slot forKey:key];
    }
    return slot;
}

- (void)_pdRemoveSlotFor:(NSSplitViewItemAccessoryViewController *)accessory
{
    NSValue *key = [NSValue valueWithNonretainedObject:accessory];
    _NSSplitViewItemAccessorySlot *slot = [_slots objectForKey:key];

    [[accessory view] removeFromSuperview];
    [slot removeFromSuperview];
    [_slots removeObjectForKey:key];
}

static CGFloat accessoryHeight(NSSplitViewItemAccessoryViewController *accessory)
{
    NSView *view = [accessory view];
    CGFloat height = [view fittingSize].height;

    if (!(height > 0))
        height = NSHeight([view frame]);
    if ([accessory automaticallyAppliesContentInsets])
        height += 2 * PDAccessoryInsetY;
    return height;
}

// how much of the item the accessory takes, less while it is being hidden or shown
static CGFloat visibleAccessoryHeight(NSSplitViewItemAccessoryViewController *accessory)
{
    CGFloat fraction = [accessory _pdRevealFraction];

    return fraction > 0 ? accessoryHeight(accessory) * fraction : 0;
}

// places the accessory in its slot, the slot spanning the part of the content not under a neighbour; while it is being
// hidden or shown the accessory keeps its height and slides under the edge it runs along
- (CGFloat)_pdPlace:(NSSplitViewItemAccessoryViewController *)accessory atY:(CGFloat)y fromTop:(BOOL)fromTop
{
    _NSSplitViewItemAccessorySlot *slot = [self _pdSlotFor:accessory create:YES];
    NSRect bounds = [_container bounds];
    CGFloat full = accessoryHeight(accessory), height = visibleAccessoryHeight(accessory);
    NSRect frame = NSMakeRect(NSMinX(bounds) + _overlapLeft, fromTop ? y - height : y,
                              MAX(0, NSWidth(bounds) - _overlapLeft - _overlapRight), height);
    NSRect inner;

    [slot setHidden:height <= 0];
    [slot setFrame:frame];
    inner = [slot bounds];
    if (height < full) {
        inner.size.height = full;
        inner.origin.y = fromTop ? NSMinY([slot bounds]) : NSMaxY([slot bounds]) - full;
    }
    if ([accessory automaticallyAppliesContentInsets])
        inner = NSInsetRect(inner, PDAccessoryInsetX, PDAccessoryInsetY);
    [[accessory view] setFrame:inner];
    [[accessory view] setAutoresizingMask:NSViewWidthSizable | NSViewHeightSizable];
    return height;
}

- (void)_pdLayout
{
    NSRect bounds = [self _pdLayoutArea];
    NSView *content = [self _pdContentView];

    if (_glass != nil) {
        CGFloat radius = [[self window] _cornerRadius];

        [_glass setFrame:NSInsetRect(bounds, PDSidebarInset, PDSidebarInset)];
        [_glass setCornerRadius:MAX(radius - PDSidebarInset, PDSidebarMinimumCornerRadius)];
    } else {
        [_container setFrame:bounds];
    }
    [content setFrame:[_container bounds]];

    // accessories run down from the top of the safe area and up from its bottom, the content keeps clear of them
    NSRect safe = [_container safeAreaRect];
    CGFloat y = [_container isFlipped] ? NSMinY(safe) : NSMaxY(safe), top = 0, bottom = 0;
    BOOL flipped = [_container isFlipped];

    for (NSSplitViewItemAccessoryViewController *accessory in [_item topAlignedAccessoryViewControllers]) {
        CGFloat h = [self _pdPlace:accessory atY:flipped ? y + visibleAccessoryHeight(accessory) : y fromTop:YES];

        y += flipped ? h : -h;
        top += h;
    }
    y = flipped ? NSMaxY(safe) : NSMinY(safe);
    for (NSSplitViewItemAccessoryViewController *accessory in [_item bottomAlignedAccessoryViewControllers]) {
        CGFloat h = visibleAccessoryHeight(accessory);

        [self _pdPlace:accessory atY:flipped ? y - h : y fromTop:NO];
        y += flipped ? -h : h;
        bottom += h;
    }
    [content _pdSetSafeAreaInsetAdjustment:NSEdgeInsetsMake(top, _overlapLeft, bottom, _overlapRight)];
    [self setNeedsDisplay:YES];
}

- (void)resizeSubviewsWithOldSize:(NSSize)oldSize
{
    [super resizeSubviewsWithOldSize:oldSize];
    [self _pdLayout];
}

- (void)viewDidMoveToWindow
{
    [super viewDidMoveToWindow];
    [self _pdLayout];
}

- (void)viewWillDraw
{
    NSRect safe = [_container safeAreaRect];
    NSValue *seen = objc_getAssociatedObject(self, @selector(viewWillDraw));

    // the title bar's height comes into the safe area only once the window has its chrome
    if (seen == nil || !NSEqualRects([seen rectValue], safe)) {
        objc_setAssociatedObject(self, @selector(viewWillDraw), [NSValue valueWithRect:safe], OBJC_ASSOCIATION_RETAIN);
        [self _pdLayout];
    }
    [super viewWillDraw];
}

@end

@implementation NSSplitViewItem
@synthesize viewController = _viewController, behavior = _behavior, collapsed = _collapsed, canCollapse = _canCollapse,
            minimumThickness = _minimumThickness, maximumThickness = _maximumThickness,
            preferredThicknessFraction = _preferredThicknessFraction, holdingPriority = _holdingPriority,
            springLoaded = _springLoaded, allowsFullHeightLayout = _allowsFullHeightLayout;

+ (instancetype)splitViewItemWithViewController:(NSViewController *)viewController
{
    NSSplitViewItem *i = [[[self alloc] init] autorelease];

    i->_viewController = [viewController retain];
    i->_minimumThickness = 0;
    i->_maximumThickness = -1;
    i->_preferredThicknessFraction = -1;
    i->_holdingPriority = 250;
    return i;
}

+ (instancetype)sidebarWithViewController:(NSViewController *)viewController
{
    NSSplitViewItem *i = [self splitViewItemWithViewController:viewController];

    i->_behavior = NSSplitViewItemBehaviorSidebar;
    i->_canCollapse = YES;
    i->_minimumThickness = 150;
    i->_maximumThickness = 400;
    i->_holdingPriority = 260;
    return i;
}

+ (instancetype)contentListWithViewController:(NSViewController *)viewController
{
    NSSplitViewItem *i = [self splitViewItemWithViewController:viewController];

    i->_behavior = NSSplitViewItemBehaviorContentList;
    i->_minimumThickness = 270;
    i->_maximumThickness = 400;
    return i;
}

+ (instancetype)inspectorWithViewController:(NSViewController *)viewController
{
    NSSplitViewItem *i = [self splitViewItemWithViewController:viewController];

    i->_behavior = NSSplitViewItemBehaviorInspector;
    i->_canCollapse = YES;
    i->_minimumThickness = 200;
    i->_maximumThickness = 400;
    i->_holdingPriority = 260;
    return i;
}

- (void)dealloc
{
    for (NSSplitViewItemAccessoryViewController *accessory in _topAccessories)
        [accessory _pdSetSplitViewItem:nil];
    for (NSSplitViewItemAccessoryViewController *accessory in _bottomAccessories)
        [accessory _pdSetSplitViewItem:nil];
    [_topAccessories release];
    [_bottomAccessories release];
    [_wrapper release];
    [_viewController release];
    [_animations release];
    [super dealloc];
}

- (NSView *)_pdPaneView
{
    return _wrapper != nil ? _wrapper : [_viewController view];
}

// in the macOS 26 design sidebars and inspectors are glass floating over the window
- (BOOL)_pdFloats
{
    return PDUsesLiquidGlassDesign() && (_behavior == NSSplitViewItemBehaviorSidebar || _behavior == NSSplitViewItemBehaviorInspector);
}

- (void)_pdSetSplitViewController:(NSSplitViewController *)controller
{
    _splitViewController = controller;
}

- (BOOL)_pdNeedsWrapper
{
    return [_topAccessories count] > 0 || [_bottomAccessories count] > 0 || _automaticallyAdjustsSafeAreaInsets || [self _pdFloats];
}

// the item's pane becomes or stops being a wrapper, taking the controller view's place in the split view
- (void)_pdUpdatePane
{
    NSView *old = [self _pdPaneView];
    NSView *splitView = [old superview];

    if ([self _pdNeedsWrapper] && _wrapper == nil) {
        [[old retain] autorelease];
        _wrapper = [[_NSSplitViewItemViewWrapper alloc] _initWithItem:self];
        if (splitView != nil)
            [splitView replaceSubview:old with:_wrapper];
        [(_NSSplitViewItemViewWrapper *)_wrapper _pdAdoptContent];
        [_wrapper setHidden:_collapsed];
        [(_NSSplitViewItemViewWrapper *)_wrapper _pdLayout];
        if ([splitView isKindOfClass:[NSSplitView class]])
            [(NSSplitView *)splitView adjustSubviews];
    } else if (![self _pdNeedsWrapper] && _wrapper != nil) {
        NSView *view = [_viewController view];

        [view removeFromSuperview];
        [view setFrame:[_wrapper frame]];
        if ([_wrapper superview] != nil)
            [[_wrapper superview] replaceSubview:_wrapper with:view];
        [view _pdSetSafeAreaInsetAdjustment:NSEdgeInsetsMake(0, 0, 0, 0)];
        [view setHidden:_collapsed];
        [_wrapper release];
        _wrapper = nil;
    }
}

// set directly, a collapse or expansion that is animating ends where it was going first
- (void)setCollapsed:(BOOL)collapsed
{
    [_splitViewController _pdSettleLayoutAnimation];
    _collapsed = collapsed;
    [[self _pdPaneView] setHidden:collapsed];
}

- (void)_pdSetCollapsedState:(BOOL)collapsed
{
    _collapsed = collapsed;
}

+ (id)defaultAnimationForKey:(NSString *)key
{
    return [key isEqualToString:@"collapsed"] ? PDAnimatorDefaultAnimation() : nil;
}

- (id)animator
{
    return PDAnimatorProxyForObject(self);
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

// collapsing through the animator slides the pane out while its neighbour takes the room
- (BOOL)_pdAnimateValue:(id)value forKey:(NSString *)key animation:(CAAnimation *)animation
{
    if (![key isEqualToString:@"collapsed"])
        return NO;
    return [_splitViewController _pdAnimateItem:self collapsed:[value boolValue] animation:animation];
}

- (NSInteger)titlebarSeparatorStyle
{
    return 0;
}

- (void)setTitlebarSeparatorStyle:(NSInteger)style
{
    (void)style;
}

- (BOOL)automaticallyAdjustsSafeAreaInsets
{
    return _automaticallyAdjustsSafeAreaInsets;
}

- (void)setAutomaticallyAdjustsSafeAreaInsets:(BOOL)flag
{
    if (flag == _automaticallyAdjustsSafeAreaInsets)
        return;
    _automaticallyAdjustsSafeAreaInsets = flag;
    [self _pdUpdatePane];
    [[_splitViewController splitView] adjustSubviews];
}

- (NSArray *)topAlignedAccessoryViewControllers
{
    return _topAccessories ? [[_topAccessories copy] autorelease] : [NSArray array];
}

- (NSArray *)bottomAlignedAccessoryViewControllers
{
    return _bottomAccessories ? [[_bottomAccessories copy] autorelease] : [NSArray array];
}

- (void)_pdInsertAccessory:(NSSplitViewItemAccessoryViewController *)accessory atIndex:(NSInteger)index top:(BOOL)top
{
    NSMutableArray **list = top ? &_topAccessories : &_bottomAccessories;
    BOOL appearing;

    if (accessory == nil)
        return;
    [[accessory retain] autorelease];
    [accessory removeFromParentViewController];
    if (*list == nil)
        *list = [[NSMutableArray alloc] init];
    if (index < 0 || index > (NSInteger)[*list count])
        index = (NSInteger)[*list count];
    [*list insertObject:accessory atIndex:(NSUInteger)index];
    [accessory _pdSetSplitViewItem:self];
    [_viewController addChildViewController:accessory];
    [self _pdUpdatePane];
    appearing = [_wrapper window] != nil;
    if (appearing)
        [accessory viewWillAppear];
    [(_NSSplitViewItemViewWrapper *)_wrapper _pdLayout];
    if (appearing)
        [accessory viewDidAppear];
}

- (void)_pdAccessoryWillLeave:(NSSplitViewItemAccessoryViewController *)accessory
{
    BOOL disappearing = [_wrapper window] != nil;

    [[accessory retain] autorelease];
    if (disappearing)
        [accessory viewWillDisappear];
    [(_NSSplitViewItemViewWrapper *)_wrapper _pdRemoveSlotFor:accessory];
    [_topAccessories removeObjectIdenticalTo:accessory];
    [_bottomAccessories removeObjectIdenticalTo:accessory];
    [accessory _pdSetSplitViewItem:nil];
    if (disappearing)
        [accessory viewDidDisappear];
    [self _pdUpdatePane];
    if ([_wrapper isKindOfClass:[_NSSplitViewItemViewWrapper class]])
        [(_NSSplitViewItemViewWrapper *)_wrapper _pdLayout];
}

- (void)_pdAccessoriesDidChange
{
    [(_NSSplitViewItemViewWrapper *)_wrapper _pdLayout];
}

- (void)setTopAlignedAccessoryViewControllers:(NSArray *)controllers
{
    while ([_topAccessories count] > 0)
        [self removeTopAlignedAccessoryViewControllerAtIndex:(NSInteger)[_topAccessories count] - 1];
    for (NSSplitViewItemAccessoryViewController *accessory in controllers)
        [self addTopAlignedAccessoryViewController:accessory];
}

- (void)addTopAlignedAccessoryViewController:(NSSplitViewItemAccessoryViewController *)childViewController
{
    [self _pdInsertAccessory:childViewController atIndex:(NSInteger)[_topAccessories count] top:YES];
}

- (void)insertTopAlignedAccessoryViewController:(NSSplitViewItemAccessoryViewController *)childViewController atIndex:(NSInteger)index
{
    [self _pdInsertAccessory:childViewController atIndex:index top:YES];
}

- (void)removeTopAlignedAccessoryViewControllerAtIndex:(NSInteger)index
{
    [[_topAccessories objectAtIndex:(NSUInteger)index] removeFromParentViewController];
}

- (void)setBottomAlignedAccessoryViewControllers:(NSArray *)controllers
{
    while ([_bottomAccessories count] > 0)
        [self removeBottomAlignedAccessoryViewControllerAtIndex:(NSInteger)[_bottomAccessories count] - 1];
    for (NSSplitViewItemAccessoryViewController *accessory in controllers)
        [self addBottomAlignedAccessoryViewController:accessory];
}

- (void)addBottomAlignedAccessoryViewController:(NSSplitViewItemAccessoryViewController *)childViewController
{
    [self _pdInsertAccessory:childViewController atIndex:(NSInteger)[_bottomAccessories count] top:NO];
}

- (void)insertBottomAlignedAccessoryViewController:(NSSplitViewItemAccessoryViewController *)childViewController atIndex:(NSInteger)index
{
    [self _pdInsertAccessory:childViewController atIndex:index top:NO];
}

- (void)removeBottomAlignedAccessoryViewControllerAtIndex:(NSInteger)index
{
    [[_bottomAccessories objectAtIndex:(NSUInteger)index] removeFromParentViewController];
}

@end

@implementation NSSplitViewController
@synthesize splitView = _splitView;

- (void)_pdCommonInit
{
    if (_items == nil)
        _items = [[NSMutableArray alloc] init];
    if (_splitView == nil) {
        _splitView = [[NSSplitView alloc] initWithFrame:NSMakeRect(0, 0, 400, 300)];
        [_splitView setVertical:YES];
    }
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(_pdSplitViewWillResize:)
                                                 name:NSSplitViewWillResizeSubviewsNotification object:_splitView];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(_pdSplitViewDidResize:)
                                                 name:NSSplitViewDidResizeSubviewsNotification object:_splitView];
}

- (instancetype)initWithNibName:(NSString *)nibName bundle:(NSBundle *)bundle
{
    if ((self = [super initWithNibName:nibName bundle:bundle])) {
        [self _pdCommonInit];
    }
    return self;
}

- (instancetype)initWithCoder:(NSCoder *)coder
{
    if ((self = [super initWithCoder:coder])) {
        [self _pdCommonInit];
    }
    return self;
}

- (void)dealloc
{
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    for (NSSplitViewItem *item in _items)
        [item _pdSetSplitViewController:nil];
    [_splitView release];
    [_items release];
    [super dealloc];
}

- (void)loadView
{
    [self setView:_splitView];
}

- (NSView *)view
{
    if ([super view] == nil)
        [self setView:_splitView];
    return [super view];
}

- (NSArray *)splitViewItems { return [[_items copy] autorelease]; }

- (void)setSplitViewItems:(NSArray *)items
{
    for (NSSplitViewItem *i in [[_items copy] autorelease])
        [self removeSplitViewItem:i];
    for (NSSplitViewItem *i in items)
        [self addSplitViewItem:i];
}

- (void)insertSplitViewItem:(NSSplitViewItem *)item atIndex:(NSInteger)index
{
    if (index < 0 || index > (NSInteger)[_items count])
        index = [_items count];
    [_items insertObject:item atIndex:index];
    [item _pdSetSplitViewController:self];
    [item _pdUpdatePane];
    [_splitView addSubview:[item _pdPaneView]];
    [_splitView adjustSubviews];
}

- (void)addSplitViewItem:(NSSplitViewItem *)item { [self insertSplitViewItem:item atIndex:[_items count]]; }

- (void)removeSplitViewItem:(NSSplitViewItem *)item
{
    NSView *pane = [item _pdPaneView];

    [_splitView _pdClearLaidOutFrameOfSubview:pane];
    [pane removeFromSuperview];
    [item _pdSetSplitViewController:nil];
    [_items removeObject:item];
    [_splitView adjustSubviews];
}

- (NSSplitViewItem *)splitViewItemForViewController:(NSViewController *)viewController
{
    for (NSSplitViewItem *i in _items) {
        if ([i viewController] == viewController)
            return i;
    }
    return nil;
}

// the first item with the behaviour collapses or expands, animated as on macOS
- (void)_pdToggleItemWithBehavior:(NSSplitViewItemBehavior)behavior
{
    for (NSSplitViewItem *i in _items) {
        if ([i behavior] == behavior) {
            [[i animator] setCollapsed:![i isCollapsed]];
            if (!PDAnimatorIsAnimating(self, @"_pdLayoutProgress"))
                [_splitView adjustSubviews];
            return;
        }
    }
}

- (void)toggleSidebar:(id)sender
{
    [self _pdToggleItemWithBehavior:NSSplitViewItemBehaviorSidebar];
}

- (void)toggleInspector:(id)sender
{
    [self _pdToggleItemWithBehavior:NSSplitViewItemBehaviorInspector];
}

// the split view lays out from the frames it gave, not those of panes stretched under a neighbour
- (void)_pdSplitViewWillResize:(NSNotification *)note
{
    // the split view laying itself out again ends a collapse or expansion that was animating
    if (note != nil)
        [self _pdSettleLayoutAnimation];
    for (NSSplitViewItem *item in _items) {
        NSView *pane = [item _pdPaneView];
        NSValue *laid = objc_getAssociatedObject(pane, @selector(_pdSplitViewWillResize:));

        if (laid != nil) {
            [pane setFrame:[laid rectValue]];
            objc_setAssociatedObject(pane, @selector(_pdSplitViewWillResize:), nil, OBJC_ASSOCIATION_RETAIN);
        }
        [_splitView _pdClearLaidOutFrameOfSubview:pane];
    }
}

// an item that lets sidebars and inspectors float over it runs under the glass of its neighbours, its safe area
// keeping clear of them, and is drawn before them
- (void)_pdSplitViewDidResize:(NSNotification *)note
{
    NSMutableArray *overlaid = [NSMutableArray array];
    NSUInteger count = [_items count];

    for (NSUInteger i = 0; i < count; i++) {
        NSSplitViewItem *item = [_items objectAtIndex:i];
        NSView *pane = [item _pdPaneView];
        NSRect laid = [pane frame], frame = laid;
        CGFloat left = 0, right = 0;

        if (![pane isKindOfClass:[_NSSplitViewItemViewWrapper class]])
            continue;
        if ([item automaticallyAdjustsSafeAreaInsets] && ![pane isHidden] && [_splitView isVertical]) {
            NSSplitViewItem *before = i > 0 ? [_items objectAtIndex:i - 1] : nil;
            NSSplitViewItem *after = i + 1 < count ? [_items objectAtIndex:i + 1] : nil;

            if ([before _pdFloats] && ![[before _pdPaneView] isHidden]) {
                CGFloat x = NSMinX([[before _pdPaneView] frame]);

                left = NSMinX(frame) - x;
                frame.origin.x = x;
                frame.size.width += left;
            }
            if ([after _pdFloats] && ![[after _pdPaneView] isHidden]) {
                CGFloat x = NSMaxX([[after _pdPaneView] frame]);

                right = x - NSMaxX(frame);
                frame.size.width += right;
            }
        }
        if (left > 0 || right > 0) {
            objc_setAssociatedObject(pane, @selector(_pdSplitViewWillResize:), [NSValue valueWithRect:laid], OBJC_ASSOCIATION_RETAIN);
            [_splitView _pdSetLaidOutFrame:laid ofSubview:pane];
            [pane setFrame:frame];
            [overlaid addObject:pane];
        }
        [(_NSSplitViewItemViewWrapper *)pane _pdSetOverlapLeft:MAX(left, 0) right:MAX(right, 0)];
    }
    [_splitView _pdSetOverlaidSubviews:overlaid];
}

@end

// the panes of a split view moving from one layout to another as items collapse and expand
@interface _NSSplitViewLayoutAnimation : NSObject {
@public
    NSArray *_panes;
    NSRect *_from, *_to, *_resting;
    BOOL *_moving, *_hides;
    CGFloat _progress;
}
@end

@implementation _NSSplitViewLayoutAnimation

- (instancetype)_initWithPanes:(NSArray *)panes
{
    NSUInteger count = [panes count];

    if ((self = [super init]) == nil)
        return nil;
    _panes = [panes copy];
    _from = calloc(count, sizeof *_from);
    _to = calloc(count, sizeof *_to);
    _resting = calloc(count, sizeof *_resting);
    _moving = calloc(count, sizeof *_moving);
    _hides = calloc(count, sizeof *_hides);
    if (_from == NULL || _to == NULL || _resting == NULL || _moving == NULL || _hides == NULL) {
        [self release];
        return nil;
    }
    return self;
}

- (void)dealloc
{
    [_panes release];
    free(_from);
    free(_to);
    free(_resting);
    free(_moving);
    free(_hides);
    [super dealloc];
}

@end

static char PDLayoutAnimationKey;

static CGFloat paneStart(NSRect rect, BOOL vertical)
{
    return vertical ? NSMinX(rect) : NSMinY(rect);
}

static CGFloat paneLength(NSRect rect, BOOL vertical)
{
    return vertical ? NSWidth(rect) : NSHeight(rect);
}

static NSRect paneRect(NSRect bounds, CGFloat start, CGFloat length, BOOL vertical)
{
    return vertical ? NSMakeRect(start, NSMinY(bounds), length, NSHeight(bounds))
                    : NSMakeRect(NSMinX(bounds), start, NSWidth(bounds), length);
}

// a collapsed pane is a sliver at its outer edge
static NSRect sliver(NSRect rect, BOOL leading, BOOL vertical)
{
    CGFloat edge = leading ? paneStart(rect, vertical) : paneStart(rect, vertical) + paneLength(rect, vertical);

    return vertical ? NSMakeRect(edge, NSMinY(rect), 0, NSHeight(rect)) : NSMakeRect(NSMinX(rect), edge, NSWidth(rect), 0);
}

static NSRect interpolateRect(NSRect a, NSRect b, CGFloat t)
{
    return NSMakeRect(a.origin.x + (b.origin.x - a.origin.x) * t, a.origin.y + (b.origin.y - a.origin.y) * t,
                      a.size.width + (b.size.width - a.size.width) * t, a.size.height + (b.size.height - a.size.height) * t);
}

@implementation NSSplitViewController (PDLayoutAnimation)

// a sidebar, and a pane before others, collapse towards their leading edge; an inspector and the last pane towards
// their trailing one
- (BOOL)_pdItemCollapsesToLeadingEdge:(NSUInteger)index
{
    NSSplitViewItemBehavior behavior = [[_items objectAtIndex:index] behavior];

    if (behavior == NSSplitViewItemBehaviorInspector)
        return NO;
    return behavior == NSSplitViewItemBehaviorSidebar || index + 1 < [_items count];
}

// the visible item that gives way: the lowest holding priority, plain content before a content list, then the nearest
- (NSUInteger)_pdGivingItemNear:(NSUInteger)changed
{
    NSUInteger best = NSNotFound, count = [_items count];

    for (NSUInteger i = 0; i < count; i++) {
        NSSplitViewItem *item = [_items objectAtIndex:i], *other;

        if ([item isCollapsed])
            continue;
        if (best == NSNotFound) {
            best = i;
            continue;
        }
        other = [_items objectAtIndex:best];
        if ([item holdingPriority] != [other holdingPriority]) {
            if ([item holdingPriority] < [other holdingPriority])
                best = i;
        } else if (([item behavior] == NSSplitViewItemBehaviorDefault) != ([other behavior] == NSSplitViewItemBehaviorDefault)) {
            if ([item behavior] == NSSplitViewItemBehaviorDefault)
                best = i;
        } else if (labs((long)i - (long)changed) < labs((long)best - (long)changed)) {
            best = i;
        }
    }
    return best;
}

// the frames of the panes with each item in its state: collapsed panes out, the item that gives way taking what the
// others leave, each of them keeping its thickness, as holding priorities lay a split view out on macOS
- (void)_pdTargetFrames:(NSRect *)frames thickness:(const CGFloat *)thickness changed:(NSUInteger)changed
{
    NSRect bounds = [_splitView bounds];
    BOOL vertical = [_splitView isVertical];
    CGFloat divider = [_splitView dividerThickness], used = 0, position = paneStart(bounds, vertical);
    NSUInteger count = [_items count], visible = 0, giving = [self _pdGivingItemNear:changed];

    for (NSUInteger i = 0; i < count; i++) {
        if ([[_items objectAtIndex:i] isCollapsed])
            continue;
        visible++;
        if (i != giving)
            used += thickness[i];
    }
    for (NSUInteger i = 0; i < count; i++) {
        BOOL collapsed = [[_items objectAtIndex:i] isCollapsed];
        CGFloat length = collapsed ? 0 : i != giving ? thickness[i]
                                                    : MAX(paneLength(bounds, vertical) - used - divider * (visible - 1.0), 0);

        frames[i] = paneRect(bounds, position, length, vertical);
        if (!collapsed)
            position += length + divider;
    }
}

- (CGFloat)_pdLayoutProgress
{
    _NSSplitViewLayoutAnimation *animation = objc_getAssociatedObject(self, &PDLayoutAnimationKey);

    return animation != nil ? animation->_progress : 1;
}

- (void)_pdSetLayoutProgress:(CGFloat)progress
{
    _NSSplitViewLayoutAnimation *animation = objc_getAssociatedObject(self, &PDLayoutAnimationKey);
    NSUInteger count;

    if (animation == nil)
        return;
    count = [animation->_panes count];
    animation->_progress = progress;
    [self _pdSplitViewWillResize:nil];
    for (NSUInteger i = 0; i < count; i++)
        if (animation->_moving[i])
            [[animation->_panes objectAtIndex:i] setFrame:interpolateRect(animation->_from[i], animation->_to[i], progress)];
    [self _pdSplitViewDidResize:nil];
    [_splitView setNeedsDisplay:YES];
}

// the end of the animation: panes that collapsed are hidden, keeping the thickness they come back with
- (void)_pdFinishLayoutAnimation:(_NSSplitViewLayoutAnimation *)animation
{
    NSUInteger count = [animation->_panes count];

    if (objc_getAssociatedObject(self, &PDLayoutAnimationKey) != animation)
        return;
    [[animation retain] autorelease];
    objc_setAssociatedObject(self, &PDLayoutAnimationKey, nil, OBJC_ASSOCIATION_RETAIN);
    PDAnimatorApply(^{
        [self _pdSplitViewWillResize:nil];
        for (NSUInteger i = 0; i < count; i++) {
            NSView *pane = [animation->_panes objectAtIndex:i];

            if (!animation->_moving[i])
                continue;
            [pane setFrame:animation->_hides[i] ? animation->_resting[i] : animation->_to[i]];
            if (animation->_hides[i])
                [pane setHidden:YES];
            if ([pane isKindOfClass:[_NSSplitViewItemViewWrapper class]])
                [(_NSSplitViewItemViewWrapper *)pane _pdSetSlideExtent:0 leading:NO vertical:NO];
        }
        [self _pdSplitViewDidResize:nil];
    });
    [_splitView setNeedsDisplay:YES];
}

- (void)_pdSettleLayoutAnimation
{
    _NSSplitViewLayoutAnimation *animation = objc_getAssociatedObject(self, &PDLayoutAnimationKey);

    if (animation == nil)
        return;
    PDAnimatorStop(self, @"_pdLayoutProgress");
    [self _pdFinishLayoutAnimation:animation];
}

// the item's pane slides out or in over its outer edge while the item that gives way takes or yields the room; one that
// is moving already goes on from where it is
- (BOOL)_pdAnimateItem:(NSSplitViewItem *)item collapsed:(BOOL)collapsed animation:(CAAnimation *)template
{
    _NSSplitViewLayoutAnimation *running = objc_getAssociatedObject(self, &PDLayoutAnimationKey);
    NSUInteger count = [_items count], changed = [_items indexOfObjectIdenticalTo:item];
    NSMutableArray *panes = [NSMutableArray array];
    _NSSplitViewLayoutAnimation *animation;

    if (collapsed == [item isCollapsed])
        return running != nil;
    if (changed == NSNotFound || count < 2 || [_splitView window] == nil)
        return NO;
    for (NSSplitViewItem *i in _items) {
        if ([[i _pdPaneView] superview] != _splitView)
            return NO;
        [panes addObject:[i _pdPaneView]];
    }
    if ((animation = [[[_NSSplitViewLayoutAnimation alloc] _initWithPanes:panes] autorelease]) == nil)
        return NO;

    PDAnimatorApply(^{
        BOOL vertical = [_splitView isVertical];
        CGFloat *thickness = calloc(count, sizeof *thickness);
        BOOL *wasHidden = calloc(count, sizeof *wasHidden);

        [self _pdSplitViewWillResize:nil];
        for (NSUInteger i = 0; i < count; i++) {
            NSView *pane = [panes objectAtIndex:i];
            NSSplitViewItem *it = [_items objectAtIndex:i];

            animation->_from[i] = [pane frame];
            wasHidden[i] = [pane isHidden];
            if (running != nil && [running->_panes count] == count && [running->_panes objectAtIndex:i] == pane && running->_moving[i])
                thickness[i] = paneLength(running->_resting[i], vertical);
            else
                thickness[i] = paneLength(animation->_from[i], vertical);
            if (thickness[i] < 1)
                thickness[i] = MAX([it minimumThickness], floor(paneLength([_splitView bounds], vertical) / 4));
        }
        [item _pdSetCollapsedState:collapsed];
        [self _pdTargetFrames:animation->_to thickness:thickness changed:changed];

        for (NSUInteger i = 0; i < count; i++) {
            NSView *pane = [panes objectAtIndex:i];
            BOOL leading = [self _pdItemCollapsesToLeadingEdge:i], hides = [[_items objectAtIndex:i] isCollapsed];

            if (wasHidden[i] && hides)
                continue;
            if (wasHidden[i])
                animation->_from[i] = sliver(animation->_to[i], leading, vertical);
            if (hides) {
                animation->_to[i] = sliver(animation->_from[i], leading, vertical);
                animation->_resting[i] = leading ? paneRect([_splitView bounds], paneStart(animation->_to[i], vertical), thickness[i], vertical)
                                                 : paneRect([_splitView bounds], paneStart(animation->_to[i], vertical) - thickness[i], thickness[i], vertical);
            } else {
                animation->_resting[i] = animation->_to[i];
            }
            animation->_hides[i] = hides;
            animation->_moving[i] = YES;
            [pane setHidden:NO];
            // a pane coming in, going out or turned back halfway slides; one that only gives way is laid out again
            if ([pane isKindOfClass:[_NSSplitViewItemViewWrapper class]]) {
                _NSSplitViewItemViewWrapper *wrapper = (_NSSplitViewItemViewWrapper *)pane;
                BOOL slides = wasHidden[i] || hides || [wrapper _pdIsSliding];

                [wrapper _pdSetSlideExtent:slides ? thickness[i] : 0 leading:leading vertical:vertical];
            }
        }
        free(thickness);
        free(wasHidden);

        objc_setAssociatedObject(self, &PDLayoutAnimationKey, animation, OBJC_ASSOCIATION_RETAIN);
        [self _pdSetLayoutProgress:0];
    });
    PDAnimatorAnimate(self, @"_pdLayoutProgress", @selector(_pdSetLayoutProgress:), PDAnimatedFloatValue(0),
                      PDAnimatedFloatValue(1), template, ^(BOOL finished) {
                          if (finished)
                              [self _pdFinishLayoutAnimation:animation];
                      });
    return YES;
}

@end
