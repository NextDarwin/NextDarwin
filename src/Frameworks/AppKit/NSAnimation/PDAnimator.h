// PDAnimator.h - the animator proxy of NSAnimatablePropertyContainer objects and the property animations it runs
// Copyright (c) 2026 The NextDarwin Project, SPDX-License-Identifier: MPL-2.0

#import <Foundation/NSObject.h>
#import <Foundation/NSGeometry.h>
#import <AppKit/NSAnimationContext.h>

@class NSString, NSArray, CAAnimation;

typedef enum {
    PDAnimatedNone,
    PDAnimatedFloat,
    PDAnimatedPoint,
    PDAnimatedSize,
    PDAnimatedRect,
    PDAnimatedColor,
} PDAnimatedKind;

// a value an animation runs between: up to four components (a colour's premultiplied sRGB), and a colour itself
typedef struct {
    PDAnimatedKind kind;
    CGFloat v[4];
    id object;
} PDAnimatedValue;

PDAnimatedValue PDAnimatedFloatValue(CGFloat value);
PDAnimatedValue PDAnimatedPointValue(NSPoint point);
PDAnimatedValue PDAnimatedSizeValue(NSSize size);
PDAnimatedValue PDAnimatedRectValue(NSRect rect);
PDAnimatedValue PDAnimatedColorValue(id color);

// what -animator returns for an object conforming to NSAnimatablePropertyContainer
id PDAnimatorProxyForObject(id object);

// what +defaultAnimationForKey: returns for an animatable key: a basic animation taking the context's duration
CAAnimation *PDAnimatorDefaultAnimation(void);

// the object's animation for key, nil when the key does not animate
CAAnimation *PDAnimatorAnimationForKey(id object, NSString *key);

// how long an animation with this template would run in the current animation context, 0 when changes apply at once
NSTimeInterval PDAnimatorDuration(CAAnimation *animation);

// asked by a setter before it applies a value: YES when an animation took the change over, an implicit one it started
// or one already running to that value, so the setter changes nothing now; NO when the setter applies it, with any
// animation of the property stopped
BOOL PDAnimatorWillSetValue(id object, NSString *key, PDAnimatedValue value);

// runs setter from one value to the other with the timing of animation and of the current animation context; completion
// runs when it ends, finished NO when it was stopped or replaced by another animation of the key
void PDAnimatorAnimate(id object, NSString *key, SEL setter, PDAnimatedValue from, PDAnimatedValue to,
                       CAAnimation *animation, void (^completion)(BOOL finished));

// runs changes as an animation's own steps: setters apply them at once, starting no implicit animation
void PDAnimatorApply(void (^changes)(void));

BOOL PDAnimatorIsAnimating(id object, NSString *key);
void PDAnimatorStop(id object, NSString *key);

// an object whose own animatable keys hold values that do not interpolate, a BOOL or an object, animates them itself
@protocol PDAnimatorCustomValues
- (BOOL)_pdAnimateValue:(id)value forKey:(NSString *)key animation:(CAAnimation *)animation;
@end

@interface NSAnimationContext (PDAnimator)
+ (NSArray *)_pdOpenGroupings;
+ (BOOL)_pdAllowsImplicitAnimation;
- (void)_pdAnimationDidStart;
- (void)_pdAnimationDidStop;
@end
