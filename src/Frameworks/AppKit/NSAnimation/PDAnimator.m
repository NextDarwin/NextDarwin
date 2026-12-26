// PDAnimator.m - animator proxies and the property animations they start, stepped by a timer
// Copyright (c) 2026 The NextDarwin Project, SPDX-License-Identifier: MPL-2.0

// A setter sent through an animator proxy, for a key the object has an animation for, animates the property from its
// value to the new one over the current animation context's duration. Each step calls the object's real setter, as
// AppKit does for a view's frame, so layout, glass and drawing follow the value as it moves. A proxy class is made for
// each target class, its setters and struct getters installed as they are first sent, since forwarding here passes no
// struct arguments or results.
#import <AppKit/PDAnimator.h>
#import <AppKit/NSAnimation.h>
#import <AppKit/NSColor.h>
#import <AppKit/NSColorSpace.h>
#import <AppKit/NSView.h>
#import <AppKit/NSWindow.h>
#import <Foundation/Foundation.h>
#import <CoreFoundation/CoreFoundation.h>
#import <QuartzCore/CAAnimation.h>
#import <QuartzCore/CABasicAnimation.h>
#import <QuartzCore/CAMediaTimingFunction.h>
#import <QuartzCore/CABase.h>
#import <objc/runtime.h>
#import <objc/message.h>
#include <math.h>
#include <string.h>

static const NSTimeInterval PDFrameInterval = 1.0 / 60;

PDAnimatedValue PDAnimatedFloatValue(CGFloat value)
{
    PDAnimatedValue result = { PDAnimatedFloat, { value, 0, 0, 0 }, nil };

    return result;
}

PDAnimatedValue PDAnimatedPointValue(NSPoint point)
{
    PDAnimatedValue result = { PDAnimatedPoint, { point.x, point.y, 0, 0 }, nil };

    return result;
}

PDAnimatedValue PDAnimatedSizeValue(NSSize size)
{
    PDAnimatedValue result = { PDAnimatedSize, { size.width, size.height, 0, 0 }, nil };

    return result;
}

PDAnimatedValue PDAnimatedRectValue(NSRect rect)
{
    PDAnimatedValue result = { PDAnimatedRect, { rect.origin.x, rect.origin.y, rect.size.width, rect.size.height }, nil };

    return result;
}

// premultiplied, so a colour coming from none or going to none keeps its hue
PDAnimatedValue PDAnimatedColorValue(id color)
{
    PDAnimatedValue result = { PDAnimatedColor, { 0, 0, 0, 0 }, color };
    NSColor *rgb;
    CGFloat r, g, b, a;

    if (color == nil)
        return result;
    if (![color isKindOfClass:[NSColor class]]) {
        result.kind = PDAnimatedNone;
        return result;
    }
    rgb = [color colorUsingColorSpace:[NSColorSpace sRGBColorSpace]];
    if (rgb == nil)
        rgb = [color colorUsingColorSpaceName:NSCalibratedRGBColorSpace];
    if (rgb == nil) {
        result.kind = PDAnimatedNone;
        return result;
    }
    [rgb getRed:&r green:&g blue:&b alpha:&a];
    result.v[0] = r * a;
    result.v[1] = g * a;
    result.v[2] = b * a;
    result.v[3] = a;
    return result;
}

static int componentCount(PDAnimatedKind kind)
{
    switch (kind) {
    case PDAnimatedFloat:
        return 1;
    case PDAnimatedPoint:
    case PDAnimatedSize:
        return 2;
    case PDAnimatedRect:
    case PDAnimatedColor:
        return 4;
    default:
        return 0;
    }
}

static PDAnimatedValue interpolate(PDAnimatedValue from, PDAnimatedValue to, double t)
{
    PDAnimatedValue result = to;

    result.object = nil;
    for (int i = 0; i < 4; i++)
        result.v[i] = from.v[i] + (to.v[i] - from.v[i]) * t;
    return result;
}

static BOOL equalValues(PDAnimatedValue a, PDAnimatedValue b)
{
    if (a.kind != b.kind || memcmp(a.v, b.v, sizeof a.v) != 0)
        return NO;
    return a.kind != PDAnimatedColor || a.object == b.object || [a.object isEqual:b.object];
}

// whether a value set while an animation runs to another is that one: within half a point, or a thousandth
static BOOL sameValue(PDAnimatedValue a, PDAnimatedValue b)
{
    int count = componentCount(a.kind);

    if (a.kind != b.kind || count == 0)
        return NO;
    if (a.kind == PDAnimatedColor && (a.object == b.object || [a.object isEqual:b.object]))
        return YES;
    for (int i = 0; i < count; i++) {
        double tolerance = a.kind == PDAnimatedFloat ? 0.001 * MAX(1.0, fabs(b.v[i])) : a.kind == PDAnimatedColor ? 1.0 / 512 : 0.5;

        if (fabs(a.v[i] - b.v[i]) > tolerance)
            return NO;
    }
    return YES;
}

static void storeValue(PDAnimatedValue *slot, PDAnimatedValue value)
{
    [value.object retain];
    [slot->object release];
    *slot = value;
}

static const char *skipQualifiers(const char *type)
{
    while (*type != '\0' && strchr("rnNoORV", *type) != NULL)
        type++;
    return type;
}

static BOOL encodingIs(const char *type, const char *a, const char *b)
{
    return strncmp(type, a, strlen(a)) == 0 || strncmp(type, b, strlen(b)) == 0;
}

static PDAnimatedKind kindForEncoding(const char *type)
{
    type = skipQualifiers(type);
    switch (*type) {
    case 'd':
    case 'f':
        return PDAnimatedFloat;
    case '@':
        return PDAnimatedColor;
    case '{':
        if (encodingIs(type, "{CGPoint=", "{_NSPoint="))
            return PDAnimatedPoint;
        if (encodingIs(type, "{CGSize=", "{_NSSize="))
            return PDAnimatedSize;
        if (encodingIs(type, "{CGRect=", "{_NSRect="))
            return PDAnimatedRect;
        return PDAnimatedNone;
    default:
        return PDAnimatedNone;
    }
}

static NSString *capitalized(NSString *key)
{
    return [[[key substringToIndex:1] uppercaseString] stringByAppendingString:[key substringFromIndex:1]];
}

// frameOrigin for setFrameOrigin:, nil for what is not a setter
static NSString *keyForSetter(SEL setter)
{
    const char *name = sel_getName(setter);
    size_t length = strlen(name);
    NSString *key;

    if (length < 5 || strncmp(name, "set", 3) != 0 || strchr(name, ':') != name + length - 1)
        return nil;
    key = [[[NSString alloc] initWithBytes:name + 3 length:length - 4 encoding:NSUTF8StringEncoding] autorelease];
    return [[[key substringToIndex:1] lowercaseString] stringByAppendingString:[key substringFromIndex:1]];
}

static SEL setterForKey(NSString *key)
{
    return NSSelectorFromString([NSString stringWithFormat:@"set%@:", capitalized(key)]);
}

static char argumentType(id object, SEL setter)
{
    Method method = class_getInstanceMethod(object_getClass(object), setter);
    char type[64];

    if (method == NULL || method_getNumberOfArguments(method) != 3)
        return '\0';
    method_getArgumentType(method, 2, type, sizeof type);
    return *skipQualifiers(type);
}

static BOOL readValue(id object, NSString *key, PDAnimatedKind kind, PDAnimatedValue *out)
{
    Class cls = object_getClass(object);
    Method method = class_getInstanceMethod(cls, NSSelectorFromString(key));
    SEL getter;
    IMP imp;
    char type[64];
    const char *t;

    if (method == NULL)
        method = class_getInstanceMethod(cls, NSSelectorFromString([@"is" stringByAppendingString:capitalized(key)]));
    if (method == NULL || method_getNumberOfArguments(method) != 2)
        return NO;
    getter = method_getName(method);
    imp = method_getImplementation(method);
    method_getReturnType(method, type, sizeof type);
    t = skipQualifiers(type);
    if (kindForEncoding(t) != kind)
        return NO;
    switch (kind) {
    case PDAnimatedFloat:
        *out = PDAnimatedFloatValue(*t == 'f' ? ((float (*)(id, SEL))imp)(object, getter) : ((double (*)(id, SEL))imp)(object, getter));
        return YES;
    case PDAnimatedPoint:
        *out = PDAnimatedPointValue(((NSPoint (*)(id, SEL))imp)(object, getter));
        return YES;
    case PDAnimatedSize:
        *out = PDAnimatedSizeValue(((NSSize (*)(id, SEL))imp)(object, getter));
        return YES;
    case PDAnimatedRect:
        *out = PDAnimatedRectValue(((NSRect (*)(id, SEL))imp)(object, getter));
        return YES;
    case PDAnimatedColor:
        *out = PDAnimatedColorValue(((id (*)(id, SEL))imp)(object, getter));
        return out->kind == PDAnimatedColor;
    default:
        return NO;
    }
}

static CGFloat unit(CGFloat value)
{
    return value < 0 ? 0 : value > 1 ? 1 : value;
}

// calls the setter with the value; one in between the ends of a colour animation is made from its components
static void sendValue(id object, SEL setter, char type, PDAnimatedValue value, BOOL exact)
{
    switch (value.kind) {
    case PDAnimatedFloat:
        if (type == 'f')
            ((void (*)(id, SEL, float))objc_msgSend)(object, setter, (float)value.v[0]);
        else
            ((void (*)(id, SEL, double))objc_msgSend)(object, setter, value.v[0]);
        break;
    case PDAnimatedPoint:
        ((void (*)(id, SEL, NSPoint))objc_msgSend)(object, setter, NSMakePoint(value.v[0], value.v[1]));
        break;
    case PDAnimatedSize:
        ((void (*)(id, SEL, NSSize))objc_msgSend)(object, setter, NSMakeSize(value.v[0], value.v[1]));
        break;
    case PDAnimatedRect:
        ((void (*)(id, SEL, NSRect))objc_msgSend)(object, setter, NSMakeRect(value.v[0], value.v[1], value.v[2], value.v[3]));
        break;
    case PDAnimatedColor: {
        id color = value.object;
        CGFloat a = value.v[3];

        if (!exact)
            color = a > 0 ? [NSColor colorWithCalibratedRed:unit(value.v[0] / a) green:unit(value.v[1] / a) blue:unit(value.v[2] / a) alpha:unit(a)]
                          : [NSColor clearColor];
        ((void (*)(id, SEL, id))objc_msgSend)(object, setter, color);
        break;
    }
    default:
        break;
    }
}

// a value an animation sets, which the setter does not take for a change of its own
static int applying;

static void applyValue(id object, SEL setter, char type, PDAnimatedValue value, BOOL exact)
{
    applying++;
    sendValue(object, setter, type, value, exact);
    applying--;
}

static double cubic(double p1, double p2, double s)
{
    double u = 1 - s;

    return 3 * u * u * s * p1 + 3 * u * s * s * p2 + s * s * s;
}

static double cubicSlope(double p1, double p2, double s)
{
    double u = 1 - s;

    return 3 * u * u * p1 + 6 * u * s * (p2 - p1) + 3 * s * s * (1 - p2);
}

// the timing curve at time t: the parameter where the curve's x is t, by Newton's method or by halving where that
// fails, gives its y; the curve's points are { x1, y1, x2, y2 }
static double timingAt(const float curve[4], double t)
{
    double s = t, lo = 0, hi = 1;

    for (int i = 0; i < 8; i++) {
        double x = cubic(curve[0], curve[2], s) - t, slope = cubicSlope(curve[0], curve[2], s);

        if (fabs(x) < 1e-7)
            return cubic(curve[1], curve[3], s);
        if (fabs(slope) < 1e-6)
            break;
        s -= x / slope;
        if (s < 0 || s > 1)
            break;
    }
    s = t;
    for (int i = 0; i < 40; i++) {
        double x = cubic(curve[0], curve[2], s);

        if (fabs(x - t) < 1e-7)
            break;
        if (x < t)
            lo = s;
        else
            hi = s;
        s = (lo + hi) / 2;
    }
    return cubic(curve[1], curve[3], s);
}

@interface PDPropertyAnimation : NSObject {
@public
    id _object;
    NSString *_key;
    SEL _setter;
    char _type;
    PDAnimatedValue _from, _to;
    BOOL _started;
    CFTimeInterval _begin, _duration;
    float _curve[4];
    CAAnimation *_animation;
    NSArray *_contexts;
    void (^_completion)(BOOL);
}
@end

@implementation PDPropertyAnimation

- (void)dealloc
{
    [_object release];
    [_key release];
    [_from.object release];
    [_to.object release];
    [_animation release];
    [_contexts release];
    [_completion release];
    [super dealloc];
}

@end

@interface PDAnimationTicker : NSObject
@end

static NSMutableArray *running;
static NSTimer *ticker;

static PDPropertyAnimation *findAnimation(id object, NSString *key)
{
    for (PDPropertyAnimation *animation in running)
        if (animation->_object == object && [animation->_key isEqualToString:key])
            return animation;
    return nil;
}

static void endAnimation(PDPropertyAnimation *animation, BOOL finished)
{
    id delegate = [animation->_animation delegate];

    [animation retain];
    [running removeObjectIdenticalTo:animation];
    if (finished)
        applyValue(animation->_object, animation->_setter, animation->_type, animation->_to, YES);
    if ([delegate respondsToSelector:@selector(animationDidStop:finished:)])
        [delegate animationDidStop:animation->_animation finished:finished];
    if (animation->_completion != nil)
        animation->_completion(finished);
    for (NSAnimationContext *context in animation->_contexts)
        [context _pdAnimationDidStop];
    [animation release];
    if ([running count] == 0 && ticker != nil) {
        [ticker invalidate];
        [ticker release];
        ticker = nil;
    }
}

@implementation PDAnimationTicker

// an animation's first step is a frame in, as Core Animation starts its animations when the changes are committed
+ (void)step:(NSTimer *)timer
{
    NSAutoreleasePool *pool = [NSAutoreleasePool new];
    CFTimeInterval now = CACurrentMediaTime();
    NSArray *animations = [[running copy] autorelease];

    for (PDPropertyAnimation *animation in animations) {
        double t;

        if ([running indexOfObjectIdenticalTo:animation] == NSNotFound)
            continue;
        if (!animation->_started) {
            id delegate = [animation->_animation delegate];

            animation->_started = YES;
            animation->_begin = now - PDFrameInterval;
            if ([delegate respondsToSelector:@selector(animationDidStart:)])
                [delegate animationDidStart:animation->_animation];
        }
        t = (now - animation->_begin) / animation->_duration;
        if (t >= 1)
            endAnimation(animation, YES);
        else
            applyValue(animation->_object, animation->_setter, animation->_type,
                       interpolate(animation->_from, animation->_to, timingAt(animation->_curve, MAX(t, 0))), NO);
    }
    [pool release];
}

@end

static void startTicker(void)
{
    if (ticker != nil)
        return;
    ticker = [[NSTimer timerWithTimeInterval:PDFrameInterval target:[PDAnimationTicker class] selector:@selector(step:)
                                    userInfo:nil repeats:YES] retain];
    [[NSRunLoop mainRunLoop] addTimer:ticker forMode:NSRunLoopCommonModes];
}

// keys made of two others: a frame of its origin and its size, bounds of theirs
static NSString *const PDCompositeKeys[2][3] = {
    { @"frame", @"frameOrigin", @"frameSize" },
    { @"bounds", @"boundsOrigin", @"boundsSize" },
};

static PDAnimatedValue partOf(PDAnimatedValue rect, BOOL origin)
{
    return origin ? PDAnimatedPointValue(NSMakePoint(rect.v[0], rect.v[1])) : PDAnimatedSizeValue(NSMakeSize(rect.v[2], rect.v[3]));
}

// a running animation of a frame or bounds goes on as an animation of the part, 1 the origin or 2 the size, left to it
static void narrowAnimation(PDPropertyAnimation *animation, int part)
{
    for (int i = 0; i < 2; i++) {
        NSString *key = PDCompositeKeys[i][part];

        if (![animation->_key isEqualToString:PDCompositeKeys[i][0]])
            continue;
        [animation->_key release];
        animation->_key = [key copy];
        animation->_setter = setterForKey(key);
        animation->_type = '{';
        storeValue(&animation->_from, partOf(animation->_from, part == 1));
        storeValue(&animation->_to, partOf(animation->_to, part == 1));
        return;
    }
}

// what an animation of key replaces: one of the key itself, of the parts of a frame or bounds, or of the whole of one
static void yieldTo(id object, NSString *key)
{
    PDPropertyAnimation *same = findAnimation(object, key);

    if (same != nil)
        endAnimation(same, NO);
    for (int i = 0; i < 2; i++) {
        if ([key isEqualToString:PDCompositeKeys[i][0]]) {
            for (int part = 1; part <= 2; part++) {
                PDPropertyAnimation *animation = findAnimation(object, PDCompositeKeys[i][part]);

                if (animation != nil)
                    endAnimation(animation, NO);
            }
        }
        for (int part = 1; part <= 2; part++) {
            PDPropertyAnimation *whole;

            if ([key isEqualToString:PDCompositeKeys[i][part]] && (whole = findAnimation(object, PDCompositeKeys[i][0])) != nil)
                narrowAnimation(whole, part == 1 ? 2 : 1);
        }
    }
}

CAAnimation *PDAnimatorDefaultAnimation(void)
{
    CABasicAnimation *animation = [CABasicAnimation animation];

    [animation setDuration:0];
    return animation;
}

CAAnimation *PDAnimatorAnimationForKey(id object, NSString *key)
{
    id animation = key != nil && [object respondsToSelector:@selector(animationForKey:)] ? [object animationForKey:key] : nil;

    return [animation isKindOfClass:[CAAnimation class]] ? animation : nil;
}

// an animation's own duration if it has one, otherwise its context's
NSTimeInterval PDAnimatorDuration(CAAnimation *animation)
{
    NSTimeInterval duration = animation != nil ? [animation duration] : 0;

    return duration > 0 ? duration : [[NSAnimationContext currentContext] duration];
}

static void startAnimation(id object, NSString *key, SEL setter, char type, PDAnimatedValue from, PDAnimatedValue to,
                           CAAnimation *template, void (^completion)(BOOL))
{
    NSTimeInterval duration = PDAnimatorDuration(template);
    CAMediaTimingFunction *timing = [template timingFunction];
    PDPropertyAnimation *animation;
    float point[2];

    [[object retain] autorelease];
    yieldTo(object, key);
    if (!(duration > 0)) {
        applyValue(object, setter, type, to, YES);
        if (completion != nil)
            completion(YES);
        return;
    }
    if (timing == nil)
        timing = [[NSAnimationContext currentContext] timingFunction];
    if (timing == nil)
        timing = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionDefault];

    animation = [[PDPropertyAnimation alloc] init];
    animation->_object = [object retain];
    animation->_key = [key copy];
    animation->_setter = setter;
    animation->_type = type;
    storeValue(&animation->_from, from);
    storeValue(&animation->_to, to);
    animation->_duration = duration;
    [timing getControlPointAtIndex:1 values:point];
    animation->_curve[0] = point[0];
    animation->_curve[1] = point[1];
    [timing getControlPointAtIndex:2 values:point];
    animation->_curve[2] = point[0];
    animation->_curve[3] = point[1];
    animation->_animation = [template retain];
    animation->_contexts = [[NSAnimationContext _pdOpenGroupings] copy];
    for (NSAnimationContext *context in animation->_contexts)
        [context _pdAnimationDidStart];
    animation->_completion = [completion copy];
    if (running == nil)
        running = [[NSMutableArray alloc] init];
    [running addObject:animation];
    [animation release];
    startTicker();
}

void PDAnimatorAnimate(id object, NSString *key, SEL setter, PDAnimatedValue from, PDAnimatedValue to,
                       CAAnimation *animation, void (^completion)(BOOL finished))
{
    startAnimation(object, key, setter, argumentType(object, setter), from, to, animation, completion);
}

void PDAnimatorApply(void (^changes)(void))
{
    applying++;
    changes();
    applying--;
}

BOOL PDAnimatorIsAnimating(id object, NSString *key)
{
    return findAnimation(object, key) != nil;
}

void PDAnimatorStop(id object, NSString *key)
{
    PDPropertyAnimation *animation = findAnimation(object, key);

    if (animation != nil)
        endAnimation(animation, NO);
}

// implicit animation is for views on screen, whose layers macOS animates, and not for the window's frame and content
// views, which follow the window
static BOOL animatesImplicitly(id object)
{
    NSWindow *window;

    if (![object isKindOfClass:[NSView class]] || (window = [(NSView *)object window]) == nil)
        return NO;
    return [(NSView *)object superview] != nil && object != [window contentView];
}

BOOL PDAnimatorWillSetValue(id object, NSString *key, PDAnimatedValue value)
{
    PDPropertyAnimation *animation;
    BOOL implicit;

    if (applying > 0)
        return NO;
    implicit = [NSAnimationContext _pdAllowsImplicitAnimation];
    if ([running count] == 0 && !implicit)
        return NO;

    if (implicit && animatesImplicitly(object)) {
        CAAnimation *template = PDAnimatorAnimationForKey(object, key);
        PDAnimatedValue from;

        if (template != nil && PDAnimatorDuration(template) > 0 && readValue(object, key, value.kind, &from)) {
            SEL setter = setterForKey(key);

            if (equalValues(from, value) && findAnimation(object, key) == nil)
                return NO;
            startAnimation(object, key, setter, argumentType(object, setter), from, value, template, nil);
            return YES;
        }
    }

    animation = findAnimation(object, key);
    if (animation != nil) {
        if (sameValue(animation->_to, value)) {
            storeValue(&animation->_to, value);
            return YES;
        }
        endAnimation(animation, NO);
        return NO;
    }
    for (int i = 0; i < 2; i++) {
        if ([key isEqualToString:PDCompositeKeys[i][0]]) {
            for (int part = 1; part <= 2; part++) {
                PDAnimatedValue wanted = partOf(value, part == 1);

                if ((animation = findAnimation(object, PDCompositeKeys[i][part])) == nil)
                    continue;
                if (sameValue(animation->_to, wanted))
                    storeValue(&animation->_to, wanted);
                else
                    endAnimation(animation, NO);
            }
            return NO;
        }
        for (int part = 1; part <= 2; part++) {
            if (![key isEqualToString:PDCompositeKeys[i][part]])
                continue;
            if ((animation = findAnimation(object, PDCompositeKeys[i][0])) == nil)
                return NO;
            if (sameValue(partOf(animation->_to, part == 1), value))
                return YES;
            narrowAnimation(animation, part == 1 ? 2 : 1);
            return NO;
        }
    }
    return NO;
}

@interface PDAnimatorProxy : NSProxy {
@public
    id _target;
}
@end

// what a setter sent through the proxy does: animate when the key has an animation, otherwise set at once
static void proxySet(PDAnimatorProxy *self, SEL setter, char type, PDAnimatedValue value)
{
    id target = self->_target;
    NSString *key = keyForSetter(setter);
    CAAnimation *animation = PDAnimatorAnimationForKey(target, key);
    PDAnimatedValue from;

    if (animation != nil && PDAnimatorDuration(animation) > 0 && readValue(target, key, value.kind, &from)) {
        startAnimation(target, key, setter, type, from, value, animation, nil);
        return;
    }
    if (key != nil)
        PDAnimatorStop(target, key);
    sendValue(target, setter, type, value, YES);
}

static BOOL animatesCustomValue(id target, NSString *key, id value)
{
    CAAnimation *animation;

    if (![target respondsToSelector:@selector(_pdAnimateValue:forKey:animation:)])
        return NO;
    animation = PDAnimatorAnimationForKey(target, key);
    if (animation == nil || !(PDAnimatorDuration(animation) > 0))
        return NO;
    return [(id<PDAnimatorCustomValues>)target _pdAnimateValue:value forKey:key animation:animation];
}

static void proxySetDouble(PDAnimatorProxy *self, SEL _cmd, double value)
{
    proxySet(self, _cmd, 'd', PDAnimatedFloatValue(value));
}

static void proxySetFloat(PDAnimatorProxy *self, SEL _cmd, float value)
{
    proxySet(self, _cmd, 'f', PDAnimatedFloatValue(value));
}

static void proxySetPoint(PDAnimatorProxy *self, SEL _cmd, NSPoint value)
{
    proxySet(self, _cmd, '{', PDAnimatedPointValue(value));
}

static void proxySetSize(PDAnimatorProxy *self, SEL _cmd, NSSize value)
{
    proxySet(self, _cmd, '{', PDAnimatedSizeValue(value));
}

static void proxySetRect(PDAnimatorProxy *self, SEL _cmd, NSRect value)
{
    proxySet(self, _cmd, '{', PDAnimatedRectValue(value));
}

static void proxySetObject(PDAnimatorProxy *self, SEL _cmd, id value)
{
    id target = self->_target;
    NSString *key = keyForSetter(_cmd);
    PDAnimatedValue color = PDAnimatedColorValue(value);

    if (color.kind == PDAnimatedColor) {
        proxySet(self, _cmd, '@', color);
        return;
    }
    if (animatesCustomValue(target, key, value))
        return;
    PDAnimatorStop(target, key);
    ((void (*)(id, SEL, id))objc_msgSend)(target, _cmd, value);
}

// a BOOL, an integer or a pointer arrives in a whole register, of which the setter's type says how much is the value
static void proxySetWord(PDAnimatorProxy *self, SEL _cmd, uintptr_t word)
{
    id target = self->_target;
    NSString *key = keyForSetter(_cmd);
    NSNumber *number = nil;

    switch (argumentType(target, _cmd)) {
    case 'c':
        number = [NSNumber numberWithChar:(char)word];
        break;
    case 'B':
    case 'C':
        number = [NSNumber numberWithUnsignedChar:(unsigned char)word];
        break;
    case 's':
        number = [NSNumber numberWithShort:(short)word];
        break;
    case 'S':
        number = [NSNumber numberWithUnsignedShort:(unsigned short)word];
        break;
    case 'i':
        number = [NSNumber numberWithInt:(int)word];
        break;
    case 'I':
        number = [NSNumber numberWithUnsignedInt:(unsigned int)word];
        break;
    case 'l':
    case 'q':
        number = [NSNumber numberWithLongLong:(long long)word];
        break;
    case 'L':
    case 'Q':
        number = [NSNumber numberWithUnsignedLongLong:(unsigned long long)word];
        break;
    }
    if (number != nil && animatesCustomValue(target, key, number))
        return;
    PDAnimatorStop(target, key);
    ((void (*)(id, SEL, uintptr_t))objc_msgSend)(target, _cmd, word);
}

static IMP targetImplementation(id target, SEL selector)
{
    return method_getImplementation(class_getInstanceMethod(object_getClass(target), selector));
}

static NSPoint proxyGetPoint(PDAnimatorProxy *self, SEL _cmd)
{
    return ((NSPoint (*)(id, SEL))targetImplementation(self->_target, _cmd))(self->_target, _cmd);
}

static NSSize proxyGetSize(PDAnimatorProxy *self, SEL _cmd)
{
    return ((NSSize (*)(id, SEL))targetImplementation(self->_target, _cmd))(self->_target, _cmd);
}

static NSRect proxyGetRect(PDAnimatorProxy *self, SEL _cmd)
{
    return ((NSRect (*)(id, SEL))targetImplementation(self->_target, _cmd))(self->_target, _cmd);
}

// the proxy's own method for one of the target's: setters, and getters of points, sizes and rects; anything else
// goes through forwarding
static IMP proxyImplementation(SEL selector, Method method)
{
    char result[64], argument[64];
    const char *type;

    method_getReturnType(method, result, sizeof result);
    if (method_getNumberOfArguments(method) == 3 && *skipQualifiers(result) == 'v' && keyForSetter(selector) != nil) {
        method_getArgumentType(method, 2, argument, sizeof argument);
        type = skipQualifiers(argument);
        switch (*type) {
        case 'd':
            return (IMP)proxySetDouble;
        case 'f':
            return (IMP)proxySetFloat;
        case '@':
            return (IMP)proxySetObject;
        case '{':
            switch (kindForEncoding(type)) {
            case PDAnimatedPoint:
                return (IMP)proxySetPoint;
            case PDAnimatedSize:
                return (IMP)proxySetSize;
            case PDAnimatedRect:
                return (IMP)proxySetRect;
            default:
                return NULL;
            }
        case '\0':
            return NULL;
        default:
            return strchr("cCsSiIlLqQB^*#:", *type) != NULL ? (IMP)proxySetWord : NULL;
        }
    }
    type = skipQualifiers(result);
    if (method_getNumberOfArguments(method) == 2 && *type == '{') {
        switch (kindForEncoding(type)) {
        case PDAnimatedPoint:
            return (IMP)proxyGetPoint;
        case PDAnimatedSize:
            return (IMP)proxyGetSize;
        case PDAnimatedRect:
            return (IMP)proxyGetRect;
        default:
            return NULL;
        }
    }
    return NULL;
}

static CFMutableDictionaryRef proxyClasses, targetClasses;

static Class proxyClassFor(Class targetClass)
{
    Class proxyClass;

    if (proxyClasses == NULL) {
        proxyClasses = CFDictionaryCreateMutable(NULL, 0, NULL, NULL);
        targetClasses = CFDictionaryCreateMutable(NULL, 0, NULL, NULL);
    }
    proxyClass = (Class)CFDictionaryGetValue(proxyClasses, targetClass);
    if (proxyClass == Nil) {
        const char *name = [[NSString stringWithFormat:@"PDAnimatorProxy_%s", class_getName(targetClass)] UTF8String];

        if ((proxyClass = objc_getClass(name)) == Nil) {
            if ((proxyClass = objc_allocateClassPair([PDAnimatorProxy class], name, 0)) == Nil)
                return [PDAnimatorProxy class];
            objc_registerClassPair(proxyClass);
        }
        CFDictionarySetValue(proxyClasses, targetClass, proxyClass);
        CFDictionarySetValue(targetClasses, proxyClass, targetClass);
    }
    return proxyClass;
}

@implementation PDAnimatorProxy

+ (void)initialize
{
}

+ (BOOL)resolveInstanceMethod:(SEL)selector
{
    Class targetClass = targetClasses != NULL ? (Class)CFDictionaryGetValue(targetClasses, self) : Nil;
    Method method = targetClass != Nil ? class_getInstanceMethod(targetClass, selector) : NULL;
    IMP imp = method != NULL ? proxyImplementation(selector, method) : NULL;

    return imp != NULL && class_addMethod(self, selector, imp, method_getTypeEncoding(method));
}

- (void)dealloc
{
    [_target release];
    [super dealloc];
}

- (NSMethodSignature *)methodSignatureForSelector:(SEL)selector
{
    return [_target methodSignatureForSelector:selector];
}

- (void)forwardInvocation:(NSInvocation *)invocation
{
    [invocation invokeWithTarget:_target];
}

- (BOOL)respondsToSelector:(SEL)selector
{
    return [_target respondsToSelector:selector];
}

- (BOOL)isKindOfClass:(Class)aClass
{
    return [_target isKindOfClass:aClass];
}

- (BOOL)conformsToProtocol:(Protocol *)protocol
{
    return [_target conformsToProtocol:protocol];
}

- (NSString *)description
{
    return [_target description];
}

- (id)animator
{
    return self;
}

@end

id PDAnimatorProxyForObject(id object)
{
    PDAnimatorProxy *proxy;

    if (object == nil)
        return nil;
    proxy = [proxyClassFor(object_getClass(object)) alloc];
    proxy->_target = [object retain];
    return [proxy autorelease];
}
