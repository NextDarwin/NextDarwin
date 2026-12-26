// NSGlassEffectView.h - a view that embeds its content view in a dynamic glass effect, and the container that merges them
// Copyright (c) 2026 The PureDarwin Project, SPDX-License-Identifier: MPL-2.0 OR BSD-2-Clause
// Copyright (c) 2026 The NextDarwin Project

#import <AppKit/NSView.h>

@class NSColor;

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, NSGlassEffectViewStyle) {
    NSGlassEffectViewStyleRegular,
    NSGlassEffectViewStyleClear
} NS_SWIFT_NAME(NSGlassEffectView.Style);

// only the contentView is guaranteed to be placed inside the glass, other subviews keep no particular order with it
@interface NSGlassEffectView : NSView {
    NSView *_contentView;
    CGFloat _cornerRadius;
    NSColor *_tintColor;
    NSGlassEffectViewStyle _style;
}
@property(nullable, strong) __kindof NSView *contentView;
@property CGFloat cornerRadius;
@property(nullable, copy) NSColor *tintColor;
@property NSGlassEffectViewStyle style;
@end

// glass effect views below the contentView are drawn above it, batched in one pass, merged when within spacing points
@interface NSGlassEffectContainerView : NSView {
    NSView *_contentView;
    CGFloat _spacing;
}
@property(nullable, strong) __kindof NSView *contentView;
@property CGFloat spacing;
@end

NS_ASSUME_NONNULL_END
