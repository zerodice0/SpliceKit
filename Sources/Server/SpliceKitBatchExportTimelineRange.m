//
//  SpliceKitBatchExportTimelineRange.m
//  Selects timeline ranges and prepares share batches from a selected range.
//

#import "SpliceKitServerInternal.h"

// Flexo's I/O actions both call _selectRange:extendRange:selectedItem:.
// For an unselected, non-skimming spine clip, a single explicit range is
// equivalent. Leave FCP to resolve selected/connected clips and mixed ranges.
static BOOL SpliceKit_trySetTimelineRange(id timeline, CMTime start, CMTime end) {
    SEL selectSel = @selector(_selectRange:extendRange:selectedItem:);
    SEL collectSel = @selector(_collectSelectionRangeForPlayback);
    if (!CMTIME_IS_NUMERIC(start) || !CMTIME_IS_NUMERIC(end) || CMTimeCompare(start, end) > 0 ||
        ![timeline respondsToSelector:selectSel] || ![timeline respondsToSelector:collectSel] ||
        ![timeline respondsToSelector:@selector(rootItem)] || !SpliceKit_editTimelineIsPaused(timeline) ||
        ![timeline respondsToSelector:@selector(isToolSkimming)] ||
        ![timeline respondsToSelector:@selector(selectedItems)] ||
        ![timeline respondsToSelector:@selector(selectedRangesOfMedia)] ||
        ((BOOL (*)(id, SEL))objc_msgSend)(timeline, @selector(isToolSkimming))) return NO;

    if ([((id (*)(id, SEL))objc_msgSend)(timeline, @selector(selectedItems)) count] > 0 ||
        [((id (*)(id, SEL))objc_msgSend)(timeline, @selector(selectedRangesOfMedia)) count] > 0) return NO;
    CMTime current = SpliceKit_readEditTime(timeline, @selector(playheadTime));
    CMTime skim = SpliceKit_readEditTime(timeline, @selector(skimmingTime));
    if (CMTIME_IS_NUMERIC(skim) && (!CMTIME_IS_NUMERIC(current) || CMTimeCompare(skim, current) != 0)) return NO;

    id sequence = ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence));
    id root = ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(rootItem));
    CMTime frame = SpliceKit_readEditTime(sequence, @selector(frameDuration));
    if (!CMTIME_IS_NUMERIC(frame) || frame.value <= 0) return NO;
    CMTime alignedStart = CMTimeConvertScale(start, frame.timescale, kCMTimeRoundingMethod_Default);
    CMTime alignedEnd = CMTimeConvertScale(end, frame.timescale, kCMTimeRoundingMethod_Default);
    if (CMTimeCompare(alignedStart, start) != 0 || CMTimeCompare(alignedEnd, end) != 0 ||
        alignedStart.value % frame.value != 0 || alignedEnd.value % frame.value != 0) return NO;

    NSSet *first = SpliceKit_itemsAtTime(root, start, 0);
    NSSet *last = SpliceKit_itemsAtTime(root, end, 0);
    Class clipClass = objc_getClass("FFAnchoredClip");
    id item = first.anyObject;
    if (!clipClass || first.count != 1 || last.count != 1 || item != last.anyObject ||
        ![item isKindOfClass:clipClass] || ![item respondsToSelector:@selector(container)] ||
        ((id (*)(id, SEL))objc_msgSend)(item, @selector(container)) != root) return NO;

    // An I/O out point on a frame boundary includes that frame.
    CMTime exclusiveEnd = CMTimeAdd(end, frame);
    CMTimeRange range = CMTimeRangeFromTimeToTime(start, exclusiveEnd);
    ((void (*)(id, SEL, CMTimeRange, BOOL, id))objc_msgSend)(timeline, selectSel, range, NO, nil);
    if (!SpliceKit_setEditPlayhead(timeline, end)) return NO;
    return SpliceKit_spinUntil(0.05, ^BOOL{
        CMTime playhead = SpliceKit_readEditTime(timeline, @selector(playheadTime));
        if (!CMTIME_IS_NUMERIC(playhead) || CMTimeCompare(playhead, end) != 0) return NO;
        CMTimeRange actual = ((CMTimeRange (*)(id, SEL))STRET_MSG)(timeline, collectSel);
        return CMTimeRangeEqual(actual, range);
    });
}

NSDictionary *SpliceKit_handleSetRange(NSDictionary *params) {
    NSNumber *startSec = params[@"startSeconds"];
    NSNumber *endSec = params[@"endSeconds"];
    if (![startSec respondsToSelector:@selector(doubleValue)] ||
        ![endSec respondsToSelector:@selector(doubleValue)] ||
        !isfinite(startSec.doubleValue) || !isfinite(endSec.doubleValue)) {
        return @{@"error": @"Finite startSeconds and endSeconds parameters required"};
    }

    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            id timeline = SpliceKit_getActiveTimelineModule();
            if (!timeline) {
                result = @{@"error": @"No active timeline module"};
                return;
            }

            double startVal = [startSec doubleValue];
            double endVal = [endSec doubleValue];

            // Build CMTimes
            SpliceKit_CMTime startTime = SpliceKit_buildCMTime(startVal, timeline);
            SpliceKit_CMTime endTime = SpliceKit_buildCMTime(endVal, timeline);

            CMTime start = {startTime.value, startTime.timescale, startTime.flags, startTime.epoch};
            CMTime end = {endTime.value, endTime.timescale, endTime.flags, endTime.epoch};
            BOOL inOk = SpliceKit_trySetTimelineRange(timeline, start, end);
            BOOL outOk = inOk;
            if (!inOk) {
                inOk = SpliceKit_seekAndMark(timeline, startTime, @"setRangeStart:");
                outOk = SpliceKit_seekAndMark(timeline, endTime, @"setRangeEnd:");
            }

            result = @{
                @"status": @"ok",
                @"startSeconds": @(startVal),
                @"endSeconds": @(endVal),
                @"rangeStartSet": @(inOk),
                @"rangeEndSet": @(outOk),
            };
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result ?: @{@"error": @"Failed to set range"};
}

