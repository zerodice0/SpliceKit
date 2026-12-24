//
//  SpliceKitBeatDetectionScenes.m
//  Detects visual cuts and optionally marks or blades them.
//

#import "SpliceKitBeatDetectionInternal.h"

#pragma mark - Scene Change Detection
//
// Detects visual cuts in timeline media by comparing histogram differences
// between consecutive frames. Optionally places markers or blades at cuts.
//
NSDictionary *SpliceKit_handleDetectSceneChanges(NSDictionary *params) {
    // Get parameters
    double threshold = [params[@"threshold"] doubleValue] ?: 0.35;
    double sampleInterval = [params[@"sampleInterval"] doubleValue] ?: 0.1; // check every 0.1s
    NSString *action = params[@"action"] ?: @"detect"; // "detect", "markers", "blade"

    // Get media URL from timeline's first clip, or use provided URL
    __block NSURL *mediaURL = nil;
    NSString *urlStr = params[@"fileURL"];
    if (urlStr) {
        mediaURL = [NSURL fileURLWithPath:urlStr];
    } else {
        // Get from timeline
        SpliceKit_executeOnMainThread(^{
            @try {
                id timeline = SpliceKit_getActiveTimelineModule();
                if (!timeline) return;
                id sequence = ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence));
                if (!sequence) return;

                // Get primary object -> containedItems -> first clip -> media URL
                SEL poSel = NSSelectorFromString(@"primaryObject");
                if (![sequence respondsToSelector:poSel]) return;
                id primaryObj = ((id (*)(id, SEL))objc_msgSend)(sequence, poSel);
                if (!primaryObj) return;

                SEL ciSel = @selector(containedItems);
                if (![primaryObj respondsToSelector:ciSel]) return;
                id items = ((id (*)(id, SEL))objc_msgSend)(primaryObj, ciSel);
                if (!items) return;

                // Find the longest clip (skip tiny remnants)
                id bestItem = nil;
                double bestDur = 0;
                for (id item in (NSArray *)items) {
                    if ([item respondsToSelector:@selector(duration)]) {
                        SpliceKit_CMTime d = ((SpliceKit_CMTime (*)(id, SEL))STRET_MSG)(item, @selector(duration));
                        double dur = (d.timescale > 0) ? (double)d.value / d.timescale : 0;
                        if (dur > bestDur) { bestDur = dur; bestItem = item; }
                    }
                }
                if (bestItem) {
                    @try {
                        id mediaObj = bestItem;
                        if ([bestItem respondsToSelector:ciSel]) {
                            id innerItems = ((id (*)(id, SEL))objc_msgSend)(bestItem, ciSel);
                            if ([innerItems isKindOfClass:[NSArray class]] && [(NSArray *)innerItems count] > 0) {
                                mediaObj = [(NSArray *)innerItems objectAtIndex:0];
                            }
                        }
                        id media = [mediaObj valueForKey:@"media"];
                        if (media) {
                            id rep = [media valueForKey:@"originalMediaRep"];
                            if (rep) {
                                id url = [rep valueForKey:@"fileURL"];
                                if (url && [url isKindOfClass:[NSURL class]]) {
                                    mediaURL = url;
                                }
                            }
                        }
                    } @catch (NSException *e) {}
                }
            } @catch (NSException *e) {
                SpliceKit_log(@"Exception getting media URL: %@", e.reason);
            }
        });
    }

    if (!mediaURL) {
        return @{@"error": @"No media file found. Open a project with media on the timeline."};
    }

    SpliceKit_log(@"Scene detection starting on: %@ (threshold=%.2f, interval=%.2fs)",
                  mediaURL.path, threshold, sampleInterval);

    double duration;
    int sampledFrames;
    NSString *errorMessage = nil;
    NSArray<NSDictionary *> *sceneChanges = SpliceKit_analyzeSceneChanges(
        mediaURL, threshold, sampleInterval, &duration, &sampledFrames, &errorMessage);
    if (!sceneChanges) return @{@"error": errorMessage};

    for (NSDictionary *change in sceneChanges) {
        SpliceKit_log(@"Scene change at %.2fs (score=%.3f)",
                      [change[@"time"] doubleValue], [change[@"score"] doubleValue]);
    }

    SpliceKit_log(@"Scene detection complete: %lu changes found in %.1fs (%d frames sampled)",
                  (unsigned long)sceneChanges.count, duration, sampledFrames);

    NSMutableDictionary *result = [@{
        @"sceneChanges": sceneChanges,
        @"count": @(sceneChanges.count),
        @"duration": @(duration),
        @"threshold": @(threshold),
        @"action": action,
        @"mediaFile": mediaURL.lastPathComponent ?: @"",
    } mutableCopy];

    if ([action isEqualToString:@"blade"]) {
        NSMutableArray *times = [NSMutableArray arrayWithCapacity:sceneChanges.count];
        for (NSDictionary *change in sceneChanges) [times addObject:change[@"time"]];
        NSDictionary *blade = SpliceKit_handleBladeAtTimes(@{@"times": times});
        result[@"applied"] = blade[@"applied"] ?: @0;
        if (blade[@"undoSteps"]) result[@"undoSteps"] = blade[@"undoSteps"];
        if (blade[@"error"]) {
            // A string error would replace the whole result in the RPC wrapper.
            result[@"error"] = @{@"code": @(-32000), @"message": blade[@"error"]};
        }
    } else if ([action isEqualToString:@"markers"] && sceneChanges.count > 0) {
        __block NSInteger applied = 0;
        SpliceKit_executeOnMainThread(^{
            @try {
                id timeline = SpliceKit_getActiveTimelineModule();
                if (!timeline) return;
                id sequence = ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence));
                if (!sequence) return;

                id root = [timeline respondsToSelector:@selector(rootItem)]
                    ? ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(rootItem)) : nil;
                if (!root) return;
                CMTime timelineStart = SpliceKit_markerTimelineStart(root);
                CMTime frameDur = SpliceKit_readEditTime(sequence, @selector(frameDuration));
                if (!CMTIME_IS_NUMERIC(frameDur) || frameDur.value <= 0) frameDur = CMTimeMake(1, 24);
                SEL addSel = @selector(actionAddMarkerToAnchoredObject:isToDo:isChapter:withRange:error:);
                if (![sequence respondsToSelector:addSel]) {
                    SpliceKit_log(@"Scene detection: sequence does not respond to actionAddMarkerToAnchoredObject:");
                    return;
                }

                typedef BOOL (*AddMarkerFn)(id, SEL, id, BOOL, BOOL, CMTimeRange, NSError **);
                AddMarkerFn addMarker = (AddMarkerFn)objc_msgSend;

                for (NSDictionary *sc in sceneChanges) {
                    double t = [sc[@"time"] doubleValue];
                    CMTime time = CMTimeAdd(timelineStart, CMTimeMakeWithSeconds(t, frameDur.timescale));
                    id targetClip = nil;
                    CMTimeRange range = SpliceKit_projectMarkerRange(root, time, frameDur, &targetClip);
                    if (!CMTIMERANGE_IS_VALID(range)) continue;
                    NSError *err = nil;
                    BOOL ok = addMarker(sequence, addSel, targetClip, NO, NO, range, &err);
                    if (ok) applied++;
                    else SpliceKit_log(@"Scene marker failed at %.2fs: %@", t, err);
                }
            } @catch (NSException *e) {
                SpliceKit_log(@"Scene action error: %@", e.reason);
            }
        });
        if (applied > 0) result[@"applied"] = @(applied);
    }

    return result;
}
