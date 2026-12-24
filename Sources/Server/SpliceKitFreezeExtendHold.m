//
//  SpliceKitFreezeExtendHold.m
//  Gives clips the media a transition needs beyond a cut by freezing their edge frames.
//

#import "SpliceKitFreezeExtendInternal.h"

static CMTimeRange SpliceKit_itemRange(id item, SEL selector) {
    return ((CMTimeRange (*)(id, SEL))STRET_MSG)(item, selector);
}

static BOOL SpliceKit_clipHasHandle(id clip, BOOL atStart, CMTime needed) {
    CMTimeRange visible = SpliceKit_itemRange(clip, @selector(clippedRange));
    CMTimeRange media = SpliceKit_itemRange(clip, @selector(unclippedRange));
    CMTime available = atStart ? CMTimeSubtract(visible.start, media.start)
                               : CMTimeSubtract(CMTimeRangeGetEnd(media), CMTimeRangeGetEnd(visible));
    return CMTimeCompare(available, needed) >= 0;
}

static BOOL SpliceKit_clipCanBeFrozen(id clip) {
    return [clip respondsToSelector:@selector(canBeRetimed)] &&
        ((BOOL (*)(id, SEL))objc_msgSend)(clip, @selector(canBeRetimed));
}

// The hold goes inside the clip and pushes later frames back. Moving the visible range with
// them hides the added part beyond the cut, so the clip looks the same and keeps its place.
static BOOL SpliceKit_freezeClipEdge(id sequence, id clip, BOOL atStart, CMTime needed, CMTime frame,
                                     BOOL *extended, NSError **error) {
    if (SpliceKit_clipHasHandle(clip, atStart, needed)) return YES;
    CMTimeRange visible = SpliceKit_itemRange(clip, @selector(clippedRange));
    CMTimeRange media = SpliceKit_itemRange(clip, @selector(unclippedRange));
    CMTime lastFrame = CMTimeSubtract(CMTimeRangeGetEnd(visible), frame);
    CMTime edge = atStart ? visible.start : CMTimeMaximum(visible.start, lastFrame);
    CMTime newEdge = kCMTimeInvalid;
    typedef BOOL (*HoldFn)(id, SEL, id, CMTime, CMTime, CMTime *, NSError **);
    if (!((HoldFn)objc_msgSend)(sequence, @selector(operationRetimeHoldPreset:holdComponentTime:duration:newHoldComponentTime:error:),
                                @[clip], edge, needed, &newEdge, error)) return NO;

    CMTime added = CMTimeSubtract(SpliceKit_itemRange(clip, @selector(unclippedRange)).duration, media.duration);
    if (atStart) visible.start = CMTimeAdd(visible.start, added);
    ((void (*)(id, SEL, CMTimeRange))objc_msgSend)(clip, @selector(setClippedRange:), visible);
    if (!CMTIME_IS_NUMERIC(added) || !SpliceKit_clipHasHandle(clip, atStart, needed)) {
        if (error) *error = [NSError errorWithDomain:@"SpliceKitFreezeExtend" code:1 userInfo:@{
            NSLocalizedDescriptionKey: @"The freeze frame did not extend the clip"}];
        return NO;
    }
    *extended = YES;
    return YES;
}

BOOL SpliceKit_addFreezeFrameHandles(id sequence, id objects, BOOL before, BOOL after,
                                     CMTime duration, BOOL *extended, NSError **error) {
    if (![sequence respondsToSelector:@selector(operationRetimeHoldPreset:holdComponentTime:duration:newHoldComponentTime:error:)] ||
        ![sequence respondsToSelector:@selector(editingFrameDuration)] || !CMTIME_IS_NUMERIC(duration)) return YES;
    CMTime frame = ((CMTime (*)(id, SEL))STRET_MSG)(sequence, @selector(editingFrameDuration));
    if (!CMTIME_IS_NUMERIC(frame) || frame.value <= 0) return YES;
    // Half of the transition lies on each side of the cut. When FCP adds transitions to both edges
    // of a clip at once, it shortens them unless every handle covers the whole transition.
    double seconds = CMTimeGetSeconds(duration) / (before && after ? 1 : 2);
    int64_t frames = (int64_t)ceil(seconds / CMTimeGetSeconds(frame) - 0.001);
    CMTime needed = CMTimeMultiply(frame, (int32_t)MAX(1, frames));

    for (id object in [objects isKindOfClass:NSArray.class] ? [objects copy] : [objects allObjects]) {
        id container = ((id (*)(id, SEL))objc_msgSend)(object, @selector(container));
        if (((BOOL (*)(id, SEL))objc_msgSend)(object, @selector(isTransition)) ||
            ![container respondsToSelector:@selector(containedItems)]) continue;
        NSArray *items = ((id (*)(id, SEL))objc_msgSend)(container, @selector(containedItems));
        NSUInteger index = [items indexOfObjectIdenticalTo:object];
        if (index == NSNotFound) continue;
        for (NSUInteger cut = before ? index : index + 1; cut <= (after ? index + 1 : index); cut++) {
            // The project's first and last edges fade within the clip and need no extra media.
            if (cut == 0 || cut >= items.count) continue;
            id left = items[cut - 1], right = items[cut];
            if (((BOOL (*)(id, SEL))objc_msgSend)(left, @selector(isTransition)) ||
                ((BOOL (*)(id, SEL))objc_msgSend)(right, @selector(isTransition))) continue;
            // Overlapping still trims both clips when one side, such as a gap, cannot be extended.
            if ((!SpliceKit_clipHasHandle(left, NO, needed) && !SpliceKit_clipCanBeFrozen(left)) ||
                (!SpliceKit_clipHasHandle(right, YES, needed) && !SpliceKit_clipCanBeFrozen(right))) continue;
            if (!SpliceKit_freezeClipEdge(sequence, left, NO, needed, frame, extended, error) ||
                !SpliceKit_freezeClipEdge(sequence, right, YES, needed, frame, extended, error)) return NO;
        }
    }
    return YES;
}
