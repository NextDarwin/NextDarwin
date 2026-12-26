// NSLayoutGuide.h - a rectangle in a view's layout that constraints position, without being a view
// Copyright (c) 2026 The NextDarwin Project, SPDX-License-Identifier: MPL-2.0 OR BSD-2-Clause

#import <Foundation/NSObject.h>
#import <AppKit/NSView.h>
#import <AppKit/NSLayoutAnchor.h>
#import <AppKit/NSModernAppKit.h>

@class NSArray, NSString, NSMutableDictionary;

NS_ASSUME_NONNULL_BEGIN

@interface NSLayoutGuide : NSObject <NSCoding> {
    NSView *_owningView;
    NSString *_identifier;
    NSRect _frame;
    NSMutableDictionary *_anchors;
}

@property(readonly) NSRect frame;
@property(assign, nullable) NSView *owningView;
@property(copy) NSString *identifier;

@property(readonly, strong) NSLayoutXAxisAnchor *leadingAnchor;
@property(readonly, strong) NSLayoutXAxisAnchor *trailingAnchor;
@property(readonly, strong) NSLayoutXAxisAnchor *leftAnchor;
@property(readonly, strong) NSLayoutXAxisAnchor *rightAnchor;
@property(readonly, strong) NSLayoutYAxisAnchor *topAnchor;
@property(readonly, strong) NSLayoutYAxisAnchor *bottomAnchor;
@property(readonly, strong) NSLayoutDimension *widthAnchor;
@property(readonly, strong) NSLayoutDimension *heightAnchor;
@property(readonly, strong) NSLayoutXAxisAnchor *centerXAnchor;
@property(readonly, strong) NSLayoutYAxisAnchor *centerYAnchor;

@property(readonly) BOOL hasAmbiguousLayout;
- (NSArray<NSLayoutConstraint *> *)constraintsAffectingLayoutForOrientation:(NSLayoutConstraintOrientation)orientation;

@end

@interface NSView (NSLayoutGuideSupport)
- (void)addLayoutGuide:(NSLayoutGuide *)guide;
- (void)removeLayoutGuide:(NSLayoutGuide *)guide;
@property(readonly, copy) NSArray<NSLayoutGuide *> *layoutGuides;
@property(readonly, strong) NSLayoutGuide *safeAreaLayoutGuide;
@property(readonly, strong) NSLayoutGuide *layoutMarginsGuide;
@end

NS_ASSUME_NONNULL_END
