// NSAnimationContext.m - animation groupings, their duration and completion handlers
// Copyright (c) 2026 The PureDarwin Project, SPDX-License-Identifier: MPL-2.0
// Copyright (c) 2026 The NextDarwin Project

#import "NSAnimationContext.h"
#import <AppKit/PDAnimator.h>
#import <Foundation/NSArray.h>
#import <Foundation/NSDictionary.h>
#import <Foundation/NSThread.h>
#import <CoreFoundation/CFRunLoop.h>
#import <QuartzCore/CATransaction.h>

// the open groupings of this thread, innermost last
static NSMutableArray *contextStack(void) {
    NSMutableDictionary *thread = [[NSThread currentThread] threadDictionary];
    NSMutableArray *stack = [thread objectForKey:@"NSAnimationContextStack"];

    if (stack == nil) {
        stack = [NSMutableArray array];
        [thread setObject:stack forKey:@"NSAnimationContextStack"];
    }
    return stack;
}

// contexts that allow implicit animation now, so a setter outside them asks nothing more
static int implicitContexts;
static NSAnimationContext *implicitContext;
static BOOL implicitResetScheduled;

@implementation NSAnimationContext

- (instancetype)init {
    if ((self = [super init]) != nil)
        _duration = 0.25;
    return self;
}

- (void)dealloc {
    [_timingFunction release];
    [_completionHandler release];
    [super dealloc];
}

- (id)copyWithZone:(NSZone *)zone {
    return [self retain];
}

+ (void)beginGrouping {
    NSAnimationContext *context = [[self alloc] init];
    NSAnimationContext *outer = [contextStack() lastObject];

    if (outer != nil)
        context->_duration = outer->_duration;
    context->_grouping = YES;
    [contextStack() addObject:context];
    [context release];
    [CATransaction begin];
}

// the completion handler runs once the animations the grouping started have ended, at once when there are none
+ (void)endGrouping {
    NSMutableArray *stack = contextStack();
    NSAnimationContext *context = [[stack lastObject] retain];

    if (context == nil)
        return;
    [stack removeLastObject];
    if (context->_allowsImplicitAnimation)
        implicitContexts--;
    context->_ended = YES;
    [CATransaction commit];
    if (context->_pendingAnimations == 0)
        [context _pdRunCompletionHandler];
    [context release];
}

// outside any grouping there is still a context, as on macOS, whose changes apply to the implicit transaction and so
// last until the run loop turns
+ (NSAnimationContext *)currentContext {
    NSAnimationContext *context = [contextStack() lastObject];

    if (context != nil)
        return context;
    if (implicitContext == nil)
        implicitContext = [[self alloc] init];
    return implicitContext;
}

+ (void)runAnimationGroup:(void (^)(NSAnimationContext *context))changes completionHandler:(void (^)(void))completionHandler {
    [self beginGrouping];
    [[self currentContext] setCompletionHandler:completionHandler];
    if (changes != nil)
        changes([self currentContext]);
    [self endGrouping];
}

+ (void)runAnimationGroup:(void (^)(NSAnimationContext *context))changes {
    [self runAnimationGroup:changes completionHandler:nil];
}

- (void)_pdImplicitContextChanged {
    if (self != implicitContext || implicitResetScheduled)
        return;
    implicitResetScheduled = YES;
    CFRunLoopPerformBlock(CFRunLoopGetMain(), kCFRunLoopCommonModes, ^{
        if (implicitContext->_allowsImplicitAnimation) {
            implicitContext->_allowsImplicitAnimation = NO;
            implicitContexts--;
        }
        [implicitContext->_timingFunction release];
        implicitContext->_timingFunction = nil;
        implicitContext->_duration = 0.25;
        implicitResetScheduled = NO;
    });
}

- (void)_pdRunCompletionHandler {
    void (^handler)(void) = _completionHandler;

    _completionHandler = nil;
    if (handler != nil) {
        handler();
        [handler release];
    }
}

- (void)setDuration:(NSTimeInterval)duration {
    _duration = duration;
    [CATransaction setAnimationDuration:duration];
    [self _pdImplicitContextChanged];
}

- (NSTimeInterval)duration {
    return _duration;
}

- (CAMediaTimingFunction *)timingFunction {
    return _timingFunction;
}

- (void)setTimingFunction:(CAMediaTimingFunction *)timingFunction {
    [timingFunction retain];
    [_timingFunction release];
    _timingFunction = timingFunction;
    [CATransaction setAnimationTimingFunction:timingFunction];
    [self _pdImplicitContextChanged];
}

- (void (^)(void))completionHandler {
    return _completionHandler;
}

- (void)setCompletionHandler:(void (^)(void))completionHandler {
    completionHandler = [completionHandler copy];
    [_completionHandler release];
    _completionHandler = completionHandler;
}

- (BOOL)allowsImplicitAnimation {
    return _allowsImplicitAnimation;
}

- (void)setAllowsImplicitAnimation:(BOOL)allows {
    allows = allows ? YES : NO;
    if (allows == _allowsImplicitAnimation)
        return;
    _allowsImplicitAnimation = allows;
    if ((_grouping && !_ended) || self == implicitContext)
        implicitContexts += allows ? 1 : -1;
    if (allows)
        [self _pdImplicitContextChanged];
}

@end

@implementation NSAnimationContext (PDAnimator)

+ (NSArray *)_pdOpenGroupings {
    return contextStack();
}

+ (BOOL)_pdAllowsImplicitAnimation {
    return implicitContexts > 0 && [[self currentContext] allowsImplicitAnimation];
}

- (void)_pdAnimationDidStart {
    _pendingAnimations++;
}

- (void)_pdAnimationDidStop {
    if (_pendingAnimations > 0 && --_pendingAnimations == 0 && _ended)
        [self _pdRunCompletionHandler];
}

@end
