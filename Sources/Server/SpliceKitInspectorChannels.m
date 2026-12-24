//
//  SpliceKitInspectorChannels.m
//  Reads and writes channel values and clears channel keyframes.
//

#import "SpliceKitInspectorInternal.h"

#pragma mark - Inspector Handlers
//
// Read and write clip properties (transform, compositing, audio volume, etc.)
// by walking FCP's channel-based parameter model.
//

// Helper: read a double from a channel at time=0 (kCMTimeIndefinite for constant)
double SpliceKit_channelValue(id channel) {
    if (!channel) return 0;
    @try {
        // Use kCMTimeIndefinite: {0, 0, 17, 0} for constant (non-keyframed) value
        SpliceKit_CMTime t = {0, 0, 17, 0};
        SEL sel = NSSelectorFromString(@"curveDoubleValueAtTime:");
        if ([channel respondsToSelector:sel]) {
            return ((double (*)(id, SEL, SpliceKit_CMTime))objc_msgSend)(channel, sel, t);
        }
        sel = NSSelectorFromString(@"doubleValueAtTime:");
        if ([channel respondsToSelector:sel]) {
            return ((double (*)(id, SEL, SpliceKit_CMTime))objc_msgSend)(channel, sel, t);
        }
    } @catch (NSException *e) {}
    return 0;
}

// Read channel value at a specific time (for keyframed parameters)
double SpliceKit_channelValueAtTime(id channel, SpliceKit_CMTime time) {
    if (!channel) return 0;
    @try {
        SEL sel = NSSelectorFromString(@"curveDoubleValueAtTime:");
        if ([channel respondsToSelector:sel]) {
            return ((double (*)(id, SEL, SpliceKit_CMTime))objc_msgSend)(channel, sel, time);
        }
        sel = NSSelectorFromString(@"doubleValueAtTime:");
        if ([channel respondsToSelector:sel]) {
            return ((double (*)(id, SEL, SpliceKit_CMTime))objc_msgSend)(channel, sel, time);
        }
    } @catch (NSException *e) {}
    return 0;
}

// Remove all existing keyframes so a constant write takes effect.
BOOL SpliceKit_removeChannelKeyframes(id channel) {
    if (!channel) return NO;
    @try {
        SEL countSel = NSSelectorFromString(@"keyframeCount");
        if (![channel respondsToSelector:countSel]) return NO;

        NSInteger count = ((NSInteger (*)(id, SEL))objc_msgSend)(channel, countSel);
        if (count <= 0) return YES;

        SEL removeAllSel = NSSelectorFromString(@"removeAllKeyframes:");
        if ([channel respondsToSelector:removeAllSel]) {
            ((void (*)(id, SEL, BOOL))objc_msgSend)(channel, removeAllSel, YES);
            return YES;
        }
    } @catch (NSException *e) {}
    return NO;
}

BOOL SpliceKit_setChannelValueAtTimeWithOptions(id channel, double value, SpliceKit_CMTime time, unsigned int options) {
    if (!channel) return NO;
    @try {
        SEL sel = NSSelectorFromString(@"setCurveDoubleValue:atTime:options:");
        if ([channel respondsToSelector:sel]) {
            ((void (*)(id, SEL, double, SpliceKit_CMTime, unsigned int))objc_msgSend)(
                channel, sel, value, time, options);
            return YES;
        }
    } @catch (NSException *e) {}
    return NO;
}

BOOL SpliceKit_setChannelValueAtTime(id channel, double value, SpliceKit_CMTime time) {
    return SpliceKit_setChannelValueAtTimeWithOptions(channel, value, time, 0);
}

// Helper: set a double on a channel
BOOL SpliceKit_setChannelValue(id channel, double value) {
    SpliceKit_CMTime t = {0, 0, 17, 0}; // kCMTimeIndefinite
    return SpliceKit_setChannelValueAtTime(channel, value, t);
}

// Static mixer drags need the same channel operation bracketing FCP uses for live edits,
// otherwise playback can cache the old gain until transport is restarted.
BOOL SpliceKit_mixerSetStaticChannelValue(id channel, double value) {
    if (!channel) return NO;

    BOOL beganOperation = NO;
    @try {
        SEL beginSel = NSSelectorFromString(@"operationBegin");
        if ([channel respondsToSelector:beginSel]) {
            ((void (*)(id, SEL))objc_msgSend)(channel, beginSel);
            beganOperation = YES;
        }
    } @catch (NSException *e) {}

    // Match FCP's own control flow: touch the current value before updating.
    (void)SpliceKit_channelValue(channel);
    BOOL ok = SpliceKit_setChannelValue(channel, value);

    @try {
        SEL endSel = NSSelectorFromString(@"operationEnd");
        if (beganOperation && [channel respondsToSelector:endSel]) {
            ((void (*)(id, SEL))objc_msgSend)(channel, endSel);
        }
    } @catch (NSException *e) {}

    return ok;
}
