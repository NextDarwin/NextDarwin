// NSBackgroundExtensionView.h - a view that extends its content to fill its own bounds
// Copyright (c) 2026 The NextDarwin Project, SPDX-License-Identifier: MPL-2.0 OR BSD-2-Clause

#import <Foundation/Foundation.h>
#import <AppKit/NSView.h>

NS_ASSUME_NONNULL_BEGIN

// laid out past the safe area, under the title bar, a sidebar or an inspector, it keeps its content in the safe area
// and fills the rest with the content's edges mirrored and blurred
@interface NSBackgroundExtensionView : NSView {
    NSView *_contentView;
    BOOL _automaticallyPlacesContentView;
}

// added as a subview and placed in the safe area unless automaticallyPlacesContentView is NO
@property(nullable, strong) NSView *contentView;

// with NO the content view's frame is left to its owner, the extension fills round wherever it is; YES by default
@property(nonatomic, assign) BOOL automaticallyPlacesContentView;

@end

NS_ASSUME_NONNULL_END
