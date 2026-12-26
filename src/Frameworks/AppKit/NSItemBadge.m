// NSItemBadge.m - a count, a short text or a dot shown on a toolbar item
// Copyright (c) 2026 The NextDarwin Project, SPDX-License-Identifier: MPL-2.0 OR BSD-2-Clause

#import <AppKit/NSItemBadge.h>
#import <AppKit/NSAttributedString.h>
#import <AppKit/NSBezierPath.h>
#import <AppKit/NSColor.h>
#import <AppKit/NSFont.h>
#import <AppKit/NSGraphicsContext.h>
#import <AppKit/NSStringDrawing.h>
#import <AppKit/NSModernAppKit.h>
#import <Foundation/NSNumberFormatter.h>

enum {
    PDBadgeCount,
    PDBadgeText,
    PDBadgeIndicator,
};

// the red capsule macOS 26 puts at a toolbar item's top trailing corner, 16 points tall, a 10 point dot for an indicator
static const CGFloat PDBadgeHeight = 16, PDBadgeDot = 10, PDBadgePadding = 5, PDBadgeFontSize = 11;

@implementation NSItemBadge

- (instancetype)_initWithText:(NSString *)text kind:(NSInteger)kind
{
    if ((self = [super init]) == nil)
        return nil;
    _text = [text copy];
    _kind = kind;
    return self;
}

+ (NSItemBadge *)badgeWithCount:(NSInteger)count
{
    NSString *text = [NSNumberFormatter localizedStringFromNumber:[NSNumber numberWithInteger:count] numberStyle:NSNumberFormatterDecimalStyle];

    if (text == nil)
        text = [NSString stringWithFormat:@"%ld", (long)count];
    return [[[self alloc] _initWithText:text kind:PDBadgeCount] autorelease];
}

+ (NSItemBadge *)badgeWithText:(NSString *)text
{
    return [[[self alloc] _initWithText:text ? text : @"" kind:PDBadgeText] autorelease];
}

+ (NSItemBadge *)indicatorBadge
{
    return [[[self alloc] _initWithText:@"" kind:PDBadgeIndicator] autorelease];
}

- (void)dealloc
{
    [_text release];
    [super dealloc];
}

- (id)copyWithZone:(NSZone *)zone
{
    return [self retain];
}

- (NSString *)text
{
    return _text;
}

- (BOOL)isEqual:(id)other
{
    return [other isKindOfClass:[NSItemBadge class]] && ((NSItemBadge *)other)->_kind == _kind && [[other text] isEqualToString:_text];
}

- (NSUInteger)hash
{
    return [_text hash] ^ (NSUInteger)_kind;
}

- (NSString *)description
{
    return [NSString stringWithFormat:@"<%@: %p \"%@\">", [self class], self, _text];
}

- (NSDictionary *)_pdTextAttributes
{
    return [NSDictionary dictionaryWithObjectsAndKeys:[NSFont boldSystemFontOfSize:PDBadgeFontSize], NSFontAttributeName,
                                                      [NSColor whiteColor], NSForegroundColorAttributeName, nil];
}

// the badge's rect when its trailing edge and top sit over the top trailing corner of rect, overhanging it a little
- (NSRect)_pdFrameForItemRect:(NSRect)rect flipped:(BOOL)flipped
{
    NSSize size;

    if (_kind == PDBadgeIndicator || [_text length] == 0)
        size = NSMakeSize(PDBadgeDot, PDBadgeDot);
    else
        size = NSMakeSize(MAX(PDBadgeHeight, ceil([_text sizeWithAttributes:[self _pdTextAttributes]].width) + 2 * PDBadgePadding), PDBadgeHeight);
    CGFloat x = NSMaxX(rect) - size.width + size.height / 3;
    CGFloat y = flipped ? NSMinY(rect) - size.height / 3 : NSMaxY(rect) - size.height + size.height / 3;
    return NSMakeRect(round(x), round(y), size.width, size.height);
}

- (void)_pdDrawInRect:(NSRect)frame
{
    NSBezierPath *capsule = [NSBezierPath bezierPathWithRoundedRect:frame xRadius:NSHeight(frame) / 2 yRadius:NSHeight(frame) / 2];

    [[NSColor systemRedColor] set];
    [capsule fill];
    if (_kind != PDBadgeIndicator && [_text length] > 0) {
        NSDictionary *attributes = [self _pdTextAttributes];
        NSSize size = [_text sizeWithAttributes:attributes];

        [_text drawAtPoint:NSMakePoint(NSMidX(frame) - size.width / 2, NSMidY(frame) - size.height / 2) withAttributes:attributes];
    }
}

@end
