//
//  SpliceKitFreezeExtendRepair.m
//  Waits for transition insertion and reads the default duration.
//

#import "SpliceKitFreezeExtendInternal.h"

BOOL SpliceKit_waitForTransitionInsertion(id timeline, NSUInteger previousCount,
                                         NSTimeInterval timeoutSeconds) {
    if (!timeline) return NO;
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:MAX(timeoutSeconds, 0.0)];
    while ([deadline timeIntervalSinceNow] > 0.0) {
        if (SpliceKit_transitionCount(timeline) > previousCount) return YES;
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
    }
    return SpliceKit_transitionCount(timeline) > previousCount;
}

double SpliceKit_defaultTransitionDurationSeconds(id timeline) {
    id sequence = ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence));
    SEL sel = @selector(defaultTransitionDurationForVideo);
    if (![sequence respondsToSelector:sel]) return 1.0;
    CMTime time = ((CMTime (*)(id, SEL))STRET_MSG)(sequence, sel);
    double seconds = CMTimeGetSeconds(time);
    return isfinite(seconds) && seconds > 0 ? MAX(seconds, 0.1) : 1.0;
}
