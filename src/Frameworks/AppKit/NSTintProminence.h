// NSTintProminence.h - how strongly the tint colour applies in a view
// Copyright (c) 2026 The NextDarwin Project, SPDX-License-Identifier: MPL-2.0 OR BSD-2-Clause

#import <Foundation/NSObjCRuntime.h>

NS_ASSUME_NONNULL_BEGIN

// primary uses the app's tint colour at full saturation and brightness, secondary applies it more subtly, none leaves
// the view untinted
typedef NS_ENUM(NSInteger, NSTintProminence) {
    NSTintProminenceAutomatic = 0,
    NSTintProminenceNone,
    NSTintProminencePrimary,
    NSTintProminenceSecondary,
};

NS_ASSUME_NONNULL_END
