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

// Unused - kept for reference
static NSString *SpliceKit_queueClipExport(id timeline, SpliceKit_CMTime startTime, SpliceKit_CMTime endTime,
                                            NSURL *fileURL, id dest) {
    // Set range for this clip
    SpliceKit_seekAndMark(timeline, startTime, @"setRangeStart:");
    SpliceKit_seekAndMark(timeline, endTime, @"setRangeEnd:");

    // Get sources for this range via shareSelection:
    SEL selSel = NSSelectorFromString(@"shareSelection:");
    if (![timeline respondsToSelector:selSel]) return @"no shareSelection: method";

    void *rawSources = ((void * (*)(id, SEL, id))objc_msgSend)(timeline, selSel, nil);
    if (!rawSources) return @"no sources for range";

    id sources = (__bridge id)rawSources;
    SpliceKit_log(@"[BatchExport] shareSelection: returned %@ (class: %@)", sources, NSStringFromClass([sources class]));

    if (![sources isKindOfClass:[NSArray class]]) {
        return [NSString stringWithFormat:@"sources not array, got %@", NSStringFromClass([sources class])];
    }
    NSUInteger sourceCount = [(NSArray *)sources count];
    if (sourceCount == 0) return @"empty sources";
    SpliceKit_log(@"[BatchExport] Got %lu sources", (unsigned long)sourceCount);

    // Create share panel silently to build CK batch objects
    Class panelClass = objc_getClass("FFConsumerSharePanel")
        ?: objc_getClass("FFSharePanel")
        ?: objc_getClass("FFBaseSharePanel");
    if (!panelClass) return @"no share panel class";
    SpliceKit_log(@"[BatchExport] Using panel class: %@", NSStringFromClass(panelClass));

    SEL createSel = NSSelectorFromString(@"sharePanelWithSource:destination:error:");
    if (![(id)panelClass respondsToSelector:createSel]) return @"panel class has no create method";

    id firstSource = [(NSArray *)sources firstObject];
    SpliceKit_log(@"[BatchExport] First source: %@ (class: %@)", firstSource, NSStringFromClass([firstSource class]));

    __unsafe_unretained id panelError = nil;
    void *rawPanel = ((void * (*)(id, SEL, id, id, __unsafe_unretained id *))objc_msgSend)(
        (id)panelClass, createSel, firstSource, dest, &panelError);
    if (!rawPanel) {
        NSString *errStr = panelError
            ? [NSString stringWithFormat:@"panel: %@",
               ((id (*)(id, SEL))objc_msgSend)(panelError, @selector(localizedDescription))]
            : @"panel creation returned nil";
        SpliceKit_log(@"[BatchExport] %@", errStr);
        return errStr;
    }
    id panel = (__bridge id)rawPanel;
    SpliceKit_log(@"[BatchExport] Panel created: %@", NSStringFromClass([panel class]));

    // Set destination URL
    SEL setURLSel = NSSelectorFromString(@"setDestinationURL:");
    if ([panel respondsToSelector:setURLSel]) {
        ((void (*)(id, SEL, id))objc_msgSend)(panel, setURLSel, [fileURL URLByDeletingLastPathComponent]);
    }

    // Extract batches
    SEL batchesSel = NSSelectorFromString(@"batches");
    if (![panel respondsToSelector:batchesSel]) return @"panel has no batches method";
    NSArray *batches = ((id (*)(id, SEL))objc_msgSend)(panel, batchesSel);
    if (!batches || ![batches isKindOfClass:[NSArray class]]) {
        SpliceKit_log(@"[BatchExport] batches returned: %@ (class: %@)", batches, batches ? NSStringFromClass([batches class]) : @"nil");
        return @"no batches";
    }
    SpliceKit_log(@"[BatchExport] Got %lu batches", (unsigned long)batches.count);
    if (batches.count == 0) return @"zero batches";

    // Log batch structure
    for (NSUInteger bi = 0; bi < batches.count; bi++) {
        id batch = batches[bi];
        SpliceKit_log(@"[BatchExport] Batch %lu: %@ (class: %@)", (unsigned long)bi, batch, NSStringFromClass([batch class]));
        SEL jobsSel = NSSelectorFromString(@"jobs");
        if ([batch respondsToSelector:jobsSel]) {
            NSArray *jobs = ((id (*)(id, SEL))objc_msgSend)(batch, jobsSel);
            SpliceKit_log(@"[BatchExport]   Jobs: %lu", (unsigned long)(jobs ? [(NSArray *)jobs count] : 0));
            if (jobs && [jobs isKindOfClass:[NSArray class]]) {
                for (id job in jobs) {
                    SEL targetsSel = NSSelectorFromString(@"targets");
                    if ([job respondsToSelector:targetsSel]) {
                        NSArray *targets = ((id (*)(id, SEL))objc_msgSend)(job, targetsSel);
                        SpliceKit_log(@"[BatchExport]     Targets: %lu", (unsigned long)(targets ? [(NSArray *)targets count] : 0));
                        if (targets && [targets isKindOfClass:[NSArray class]]) {
                            for (id target in targets) {
                                // Set destination URL on target
                                SEL setDestSel = NSSelectorFromString(@"setDestinationURL:");
                                if ([target respondsToSelector:setDestSel]) {
                                    ((void (*)(id, SEL, id))objc_msgSend)(target, setDestSel, fileURL);
                                    SpliceKit_log(@"[BatchExport]     Set target URL: %@", fileURL);
                                }
                                // Log output URLs
                                SEL outSel = NSSelectorFromString(@"outputURLs");
                                if ([target respondsToSelector:outSel]) {
                                    id urls = ((id (*)(id, SEL))objc_msgSend)(target, outSel);
                                    SpliceKit_log(@"[BatchExport]     Output URLs: %@", urls);
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    // Create exporter and queue
    Class exporterClass = objc_getClass("FFSequenceExporter");
    SEL expSel = NSSelectorFromString(@"sequenceExporterWithSelection:useTimelinePlayback:");
    if (!exporterClass || ![(id)exporterClass respondsToSelector:expSel]) return @"no exporter class";

    void *rawExporter = ((void * (*)(id, SEL, id, id))objc_msgSend)(
        (id)exporterClass, expSel, sources, nil);
    if (!rawExporter) return @"exporter creation failed";
    id exporter = (__bridge id)rawExporter;
    SpliceKit_log(@"[BatchExport] Exporter: %@", NSStringFromClass([exporter class]));

    SEL queueSel = NSSelectorFromString(@"queueShareOperationsForBatches:addToTheater:");
    if (![exporter respondsToSelector:queueSel]) return @"exporter has no queue method";

    SpliceKit_log(@"[BatchExport] Queuing %lu batches...", (unsigned long)batches.count);
    ((void (*)(id, SEL, id, BOOL))objc_msgSend)(exporter, queueSel, batches, NO);
    SpliceKit_log(@"[BatchExport] Queued successfully");
    return @"queued";
}
