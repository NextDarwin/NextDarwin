// NSSplitViewController.h - a split view whose panes are view controllers
// Copyright (c) 2026 The PureDarwin Project, SPDX-License-Identifier: MPL-2.0 OR BSD-2-Clause
// Copyright (c) 2026 The NextDarwin Project

#import <AppKit/NSViewController.h>
#import <AppKit/NSAnimation.h>

@class NSSplitView, NSSplitViewItem, NSSplitViewController, NSSplitViewItemAccessoryViewController, NSMutableArray, NSArray, NSDictionary;

typedef NS_ENUM(NSInteger, NSSplitViewItemBehavior) {
    NSSplitViewItemBehaviorDefault = 0,
    NSSplitViewItemBehaviorSidebar = 1,
    NSSplitViewItemBehaviorContentList = 2,
    NSSplitViewItemBehaviorInspector = 3,
};

// collapsed animates through the animator, the pane sliding out over its outer edge
@interface NSSplitViewItem : NSObject <NSAnimatablePropertyContainer> {
    NSViewController *_viewController;
    NSSplitViewItemBehavior _behavior;
    BOOL _collapsed, _canCollapse, _springLoaded, _allowsFullHeightLayout;
    CGFloat _minimumThickness, _maximumThickness, _preferredThicknessFraction;
    float _holdingPriority;
    BOOL _automaticallyAdjustsSafeAreaInsets;
    NSMutableArray *_topAccessories, *_bottomAccessories;
    NSView *_wrapper;
    NSSplitViewController *_splitViewController;
    NSDictionary *_animations;
}
+ (instancetype)splitViewItemWithViewController:(NSViewController *)viewController;
+ (instancetype)sidebarWithViewController:(NSViewController *)viewController;
+ (instancetype)contentListWithViewController:(NSViewController *)viewController;
+ (instancetype)inspectorWithViewController:(NSViewController *)viewController;
@property(retain) NSViewController *viewController;
@property(readonly) NSSplitViewItemBehavior behavior;
@property(getter=isCollapsed) BOOL collapsed;
@property BOOL canCollapse;
@property CGFloat minimumThickness;
@property CGFloat maximumThickness;
@property CGFloat preferredThicknessFraction;
@property float holdingPriority;
@property(getter=isSpringLoaded) BOOL springLoaded;
@property BOOL allowsFullHeightLayout;

// other items, sidebars and inspectors, float over this one's view controller, whose safe area keeps clear of them
@property BOOL automaticallyAdjustsSafeAreaInsets;

// accessories along the top and bottom of the item, see NSSplitViewItemAccessoryViewController
@property(copy) NSArray<NSSplitViewItemAccessoryViewController *> *topAlignedAccessoryViewControllers;
- (void)addTopAlignedAccessoryViewController:(NSSplitViewItemAccessoryViewController *)childViewController;
- (void)insertTopAlignedAccessoryViewController:(NSSplitViewItemAccessoryViewController *)childViewController atIndex:(NSInteger)index;
// -removeFromParentViewController on the accessory does the same
- (void)removeTopAlignedAccessoryViewControllerAtIndex:(NSInteger)index;

@property(copy) NSArray<NSSplitViewItemAccessoryViewController *> *bottomAlignedAccessoryViewControllers;
- (void)addBottomAlignedAccessoryViewController:(NSSplitViewItemAccessoryViewController *)childViewController;
- (void)insertBottomAlignedAccessoryViewController:(NSSplitViewItemAccessoryViewController *)childViewController atIndex:(NSInteger)index;
- (void)removeBottomAlignedAccessoryViewControllerAtIndex:(NSInteger)index;
@end

@interface NSSplitViewController : NSViewController {
    NSSplitView *_splitView;
    NSMutableArray *_items;
}
@property(retain) NSSplitView *splitView;
@property(copy) NSArray *splitViewItems;
- (void)addSplitViewItem:(NSSplitViewItem *)splitViewItem;
- (void)insertSplitViewItem:(NSSplitViewItem *)splitViewItem atIndex:(NSInteger)index;
- (void)removeSplitViewItem:(NSSplitViewItem *)splitViewItem;
- (NSSplitViewItem *)splitViewItemForViewController:(NSViewController *)viewController;
- (void)toggleSidebar:(id)sender;
- (void)toggleInspector:(id)sender;
@end
