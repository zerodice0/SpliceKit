//
//  SpliceKitFreezeExtendReplay.m
//  Locates the edit point while the native transition request is active.
//

#import "SpliceKitFreezeExtendInternal.h"

double SpliceKit_transitionTargetStart(id objects, id context) {
    double start = NAN, end = NAN;
    Class transition = objc_getClass("FFAnchoredTransition");
    for (id item in SpliceKit_transitionCandidateItems(objects)) {
        if ([item isKindOfClass:transition]) continue;
        double itemStart, itemEnd;
        if (SpliceKit_transitionGetItemBoundsInContext(context, item, &itemStart, &itemEnd) &&
            (!isfinite(start) || itemStart > start)) {
            start = itemStart;
            end = itemEnd;
        }
    }
    if (!isfinite(end)) return start;

    id timeline = SpliceKit_getActiveTimelineModule();
    double frame = SpliceKit_transitionFrameDurationSeconds(timeline);
    id right = SpliceKit_transitionFindRightClipNearTime(timeline, end + frame * 0.25, frame);
    double rightStart, rightEnd;
    if (SpliceKit_transitionGetItemBounds(right, &rightStart, &rightEnd) && fabs(rightStart - end) <= frame * 4) {
        return rightStart;
    }
    return start;
}
