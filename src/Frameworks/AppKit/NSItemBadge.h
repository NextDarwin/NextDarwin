// NSItemBadge.h - a count, a short text or a dot shown on a toolbar item
// Copyright (c) 2026 The NextDarwin Project, SPDX-License-Identifier: MPL-2.0 OR BSD-2-Clause

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@class NSView;

// a small indicator attached to an NSToolbarItem, for unread counts or a status
NS_REFINED_FOR_SWIFT
@interface NSItemBadge : NSObject <NSCopying> {
    NSString *_text;
    NSInteger _kind;
}

// the count localized for display
+ (NSItemBadge *)badgeWithCount:(NSInteger)count;
+ (NSItemBadge *)badgeWithText:(NSString *)text;
// a badge without text
+ (NSItemBadge *)indicatorBadge;

@property(readonly, copy) NSString *text;

@end

NS_ASSUME_NONNULL_END
