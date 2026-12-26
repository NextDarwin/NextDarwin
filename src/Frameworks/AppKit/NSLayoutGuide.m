// NSLayoutGuide.m - a rectangle in a view's layout that constraints position, without being a view
// Copyright (c) 2026 The NextDarwin Project, SPDX-License-Identifier: MPL-2.0 OR BSD-2-Clause

#import <AppKit/NSLayoutGuide.h>
#import <AppKit/NSViewLayoutRegion.h>
#import <Foundation/Foundation.h>
#import <objc/runtime.h>

@interface NSLayoutAnchor (PDItem)
- (instancetype)_initWithItem:(id)item attribute:(NSLayoutAttribute)attribute;
@end

@interface NSLayoutGuide (PDLayout)
- (BOOL)_pdIsFixed;
- (void)_pdSetFrame:(NSRect)frame;
@end

@implementation NSLayoutGuide

- (instancetype)init
{
    if ((self = [super init]) == nil)
        return nil;
    _identifier = @"";
    return self;
}

- (instancetype)initWithCoder:(NSCoder *)coder
{
    if ((self = [self init]) == nil)
        return nil;
    if ([coder allowsKeyedCoding]) {
        NSString *identifier = [coder decodeObjectForKey:@"NSIdentifier"];

        if (identifier != nil)
            [self setIdentifier:identifier];
        _owningView = [coder decodeObjectForKey:@"NSOwningView"];
    }
    return self;
}

- (void)encodeWithCoder:(NSCoder *)coder
{
    if ([coder allowsKeyedCoding]) {
        [coder encodeObject:_identifier forKey:@"NSIdentifier"];
        if ([coder respondsToSelector:@selector(encodeConditionalObject:forKey:)])
            [(id)coder encodeConditionalObject:_owningView forKey:@"NSOwningView"];
    }
}

- (void)dealloc
{
    [_identifier release];
    [_anchors release];
    [super dealloc];
}

- (NSRect)frame
{
    return _frame;
}

- (void)_pdSetFrame:(NSRect)frame
{
    _frame = frame;
}

- (BOOL)_pdIsFixed
{
    return NO;
}

- (NSView *)owningView
{
    return _owningView;
}

- (void)setOwningView:(NSView *)view
{
    _owningView = view;
}

- (NSString *)identifier
{
    return _identifier;
}

- (void)setIdentifier:(NSString *)identifier
{
    identifier = [identifier copy];
    [_identifier release];
    _identifier = identifier ? identifier : [@"" retain];
}

- (id)_pdAnchor:(Class)cls attribute:(NSLayoutAttribute)attribute
{
    NSNumber *key = [NSNumber numberWithInteger:attribute];
    NSLayoutAnchor *anchor;

    if (_anchors == nil)
        _anchors = [[NSMutableDictionary alloc] init];
    anchor = [_anchors objectForKey:key];
    if (anchor == nil) {
        anchor = [[[cls alloc] _initWithItem:self attribute:attribute] autorelease];
        [_anchors setObject:anchor forKey:key];
    }
    return anchor;
}

- (NSLayoutXAxisAnchor *)leadingAnchor
{
    return [self _pdAnchor:[NSLayoutXAxisAnchor class] attribute:NSLayoutAttributeLeading];
}

- (NSLayoutXAxisAnchor *)trailingAnchor
{
    return [self _pdAnchor:[NSLayoutXAxisAnchor class] attribute:NSLayoutAttributeTrailing];
}

- (NSLayoutXAxisAnchor *)leftAnchor
{
    return [self _pdAnchor:[NSLayoutXAxisAnchor class] attribute:NSLayoutAttributeLeft];
}

- (NSLayoutXAxisAnchor *)rightAnchor
{
    return [self _pdAnchor:[NSLayoutXAxisAnchor class] attribute:NSLayoutAttributeRight];
}

- (NSLayoutYAxisAnchor *)topAnchor
{
    return [self _pdAnchor:[NSLayoutYAxisAnchor class] attribute:NSLayoutAttributeTop];
}

- (NSLayoutYAxisAnchor *)bottomAnchor
{
    return [self _pdAnchor:[NSLayoutYAxisAnchor class] attribute:NSLayoutAttributeBottom];
}

- (NSLayoutDimension *)widthAnchor
{
    return [self _pdAnchor:[NSLayoutDimension class] attribute:NSLayoutAttributeWidth];
}

- (NSLayoutDimension *)heightAnchor
{
    return [self _pdAnchor:[NSLayoutDimension class] attribute:NSLayoutAttributeHeight];
}

- (NSLayoutXAxisAnchor *)centerXAnchor
{
    return [self _pdAnchor:[NSLayoutXAxisAnchor class] attribute:NSLayoutAttributeCenterX];
}

- (NSLayoutYAxisAnchor *)centerYAnchor
{
    return [self _pdAnchor:[NSLayoutYAxisAnchor class] attribute:NSLayoutAttributeCenterY];
}

- (BOOL)hasAmbiguousLayout
{
    return NO;
}

// the constraints on this guide that the owning view holds, for the axis asked about
- (NSArray *)constraintsAffectingLayoutForOrientation:(NSLayoutConstraintOrientation)orientation
{
    NSMutableArray *result = [NSMutableArray array];

    for (NSLayoutConstraint *c in [_owningView constraints]) {
        NSLayoutAttribute a = [c firstItem] == self ? [c firstAttribute] : [c secondItem] == self ? [c secondAttribute] : NSLayoutAttributeNotAnAttribute;
        BOOL horizontal = a == NSLayoutAttributeLeft || a == NSLayoutAttributeRight || a == NSLayoutAttributeLeading ||
                          a == NSLayoutAttributeTrailing || a == NSLayoutAttributeWidth || a == NSLayoutAttributeCenterX;

        if (a != NSLayoutAttributeNotAnAttribute && horizontal == (orientation == NSLayoutConstraintOrientationHorizontal))
            [result addObject:c];
    }
    return result;
}

- (NSString *)description
{
    return [NSString stringWithFormat:@"<%@: %p - \"%@\" %@>", [self class], self, _identifier, NSStringFromRect([self frame])];
}

@end

static char PDLayoutGuidesKey;

@implementation NSView (NSLayoutGuideSupport)

- (NSMutableArray *)_pdLayoutGuides:(BOOL)create
{
    NSMutableArray *guides = objc_getAssociatedObject(self, &PDLayoutGuidesKey);

    if (guides == nil && create) {
        guides = [NSMutableArray array];
        objc_setAssociatedObject(self, &PDLayoutGuidesKey, guides, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return guides;
}

- (void)addLayoutGuide:(NSLayoutGuide *)guide
{
    NSMutableArray *guides = [self _pdLayoutGuides:YES];

    if (guide == nil || [guides indexOfObjectIdenticalTo:guide] != NSNotFound)
        return;
    [[guide retain] autorelease];
    [[guide owningView] removeLayoutGuide:guide];
    [guides addObject:guide];
    [guide setOwningView:self];
}

- (void)removeLayoutGuide:(NSLayoutGuide *)guide
{
    NSMutableArray *guides = [self _pdLayoutGuides:NO];
    NSUInteger index = [guides indexOfObjectIdenticalTo:guide];

    if (index == NSNotFound)
        return;
    [guide setOwningView:nil];
    [guides removeObjectAtIndex:index];
}

- (NSArray *)layoutGuides
{
    NSArray *guides = [self _pdLayoutGuides:NO];

    return guides ? [[guides copy] autorelease] : [NSArray array];
}

- (NSLayoutGuide *)safeAreaLayoutGuide
{
    return [self layoutGuideForLayoutRegion:[NSViewLayoutRegion safeAreaLayoutRegionWithCornerAdaptation:NSViewLayoutRegionAdaptivityAxisNone]];
}

- (NSLayoutGuide *)layoutMarginsGuide
{
    return [self layoutGuideForLayoutRegion:[NSViewLayoutRegion marginsLayoutRegionWithCornerAdaptation:NSViewLayoutRegionAdaptivityAxisNone]];
}

@end
