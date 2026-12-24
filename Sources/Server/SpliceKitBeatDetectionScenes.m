//
//  SpliceKitBeatDetectionScenes.m
//  Detects visual cuts and optionally marks or blades them.
//

#import "SpliceKitBeatDetectionInternal.h"

@protocol SpliceKit_SceneMarkerConstruction
- (instancetype)initWithDisplayName:(NSString *)name;
@end

static id SpliceKit_sceneTimelineSequence(id timeline) {
    return [timeline respondsToSelector:@selector(sequence)]
        ? ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence)) : nil;
}

static id SpliceKit_longestSceneClip(id sequence) {
    id lock = SpliceKit_editModelLock(sequence);
    if (![lock respondsToSelector:@selector(_readLock)] ||
        ![lock respondsToSelector:@selector(_readUnlock)]) return nil;
    ((void (*)(id, SEL))objc_msgSend)(lock, @selector(_readLock));
    @try {
        if (![sequence respondsToSelector:@selector(primaryObject)]) return nil;
        id primary = ((id (*)(id, SEL))objc_msgSend)(sequence, @selector(primaryObject));
        if (![primary respondsToSelector:@selector(containedItems)]) return nil;
        id items = ((id (*)(id, SEL))objc_msgSend)(primary, @selector(containedItems));

        id longest = nil;
        double longestDuration = 0;
        for (id item in SpliceKit_mixerArrayFromContainer(items)) {
            CMTime duration = SpliceKit_readEditTime(item, @selector(duration));
            if (!CMTIME_IS_NUMERIC(duration)) continue;
            double seconds = CMTimeGetSeconds(duration);
            if (seconds > longestDuration) {
                longestDuration = seconds;
                longest = item;
            }
        }
        return longest;
    } @finally {
        ((void (*)(id, SEL))objc_msgSend)(lock, @selector(_readUnlock));
    }
}

static NSString *SpliceKit_addSceneMarkers(NSArray<NSDictionary *> *cuts, id expectedSequence,
                                         NSUInteger *addedCount) {
    __block NSString *failure = @"Could not start scene marker edit";
    __block NSUInteger applied = 0;
    SpliceKit_executeOnMainThread(^{
        id timeline = SpliceKit_getActiveTimelineModule();
        id sequence = SpliceKit_sceneTimelineSequence(timeline);
        if (expectedSequence && sequence != expectedSequence) {
            failure = @"The active project changed during scene detection";
            return;
        }
        id root = [timeline respondsToSelector:@selector(rootItem)]
            ? ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(rootItem)) : nil;
        if (!root || !sequence) {
            failure = @"No active timeline. Open a project first.";
            return;
        }
        failure = SpliceKit_openEditError(sequence);
        if (failure) return;

        Class markerClass = objc_getClass("FFAnchoredTimeMarker");
        Class objectClass = objc_getClass("FFAnchoredObject");
        SEL attach = @selector(addTimeMarker:toParent:withRange:changeDict:error:);
        SEL defaultName = @selector(defaultMarkerDisplayName);
        SEL defaultFlag = @selector(setDisplayNameIsDefault:);
        SEL todoFlag = @selector(setIsTodo:);
        SEL chapterFlag = @selector(setIsChapter:);
        if (![sequence respondsToSelector:defaultName] || ![objectClass respondsToSelector:attach] ||
            ![markerClass instancesRespondToSelector:@selector(initWithDisplayName:)] ||
            ![markerClass instancesRespondToSelector:defaultFlag] ||
            ![markerClass instancesRespondToSelector:todoFlag] ||
            ![markerClass instancesRespondToSelector:chapterFlag]) {
            failure = @"This version of Final Cut Pro cannot add scene markers in one edit";
            return;
        }

        // Projection takes a read lock. Resolve the clip-local ranges before opening the write edit.
        CMTime frame = SpliceKit_readEditTime(sequence, @selector(frameDuration));
        if (!CMTIME_IS_NUMERIC(frame) || frame.value <= 0) frame = CMTimeMake(1, 24);
        CMTime start = SpliceKit_markerTimelineStart(root);
        NSMutableArray *targets = [NSMutableArray arrayWithCapacity:cuts.count];
        NSMutableData *ranges = [NSMutableData dataWithCapacity:cuts.count * sizeof(CMTimeRange)];
        for (NSDictionary *cut in cuts) {
            CMTime time = CMTimeAdd(start, CMTimeMakeWithSeconds([cut[@"time"] doubleValue], frame.timescale));
            id target = nil;
            CMTimeRange range = SpliceKit_projectMarkerRange(root, time, frame, &target);
            if (!target || !CMTIMERANGE_IS_VALID(range)) continue;
            [targets addObject:target];
            [ranges appendBytes:&range length:sizeof(range)];
        }
        if (targets.count == 0) {
            failure = nil;
            return;
        }

        failure = SpliceKit_performTimelineEdit(@"Add Scene Markers", ^NSString *(id editTimeline, id editSequence, id editRoot) {
            if (editSequence != sequence || editRoot != root) return @"The active project changed before adding scene markers";
            NSString *name = ((id (*)(id, SEL))objc_msgSend)(editSequence, defaultName);
            if (!name.length) return @"Could not get the default marker name";

            const CMTimeRange *clipRanges = ranges.bytes;
            typedef BOOL (*AttachMarker)(id, SEL, id, id, CMTimeRange, id, NSError **);
            for (NSUInteger i = 0; i < targets.count; i++) {
                @autoreleasepool {
                    id marker = [(id<SpliceKit_SceneMarkerConstruction>)[markerClass alloc] initWithDisplayName:name];
                    if (!marker) return @"Could not create scene marker";
                    NSError *error = nil;
                    if (!((AttachMarker)objc_msgSend)(objectClass, attach, marker, targets[i], clipRanges[i], nil, &error)) {
                        if (error) return error.localizedDescription ?: @"Could not add scene marker";
                        continue; // Final Cut Pro reports existing markers as NO without an error.
                    }
                    ((void (*)(id, SEL, BOOL))objc_msgSend)(marker, defaultFlag, YES);
                    ((void (*)(id, SEL, BOOL))objc_msgSend)(marker, todoFlag, NO);
                    ((void (*)(id, SEL, BOOL))objc_msgSend)(marker, chapterFlag, NO);
                    applied++;
                }
            }
            return nil;
        });
    });
    if (!failure) *addedCount = applied;
    return failure;
}

NSDictionary *SpliceKit_handleDetectSceneChanges(NSDictionary *params) {
    if ([NSThread isMainThread]) return @{@"error": @"Scene detection cannot wait on the main thread"};
    NSNumber *thresholdValue = SpliceKit_jsonNumber(params[@"threshold"] ?: @0.35);
    NSNumber *intervalValue = SpliceKit_jsonNumber(params[@"sampleInterval"] ?: @0.1);
    if (!thresholdValue || thresholdValue.doubleValue < 0) return @{@"error": @"threshold must be a finite nonnegative number"};
    if (!intervalValue || intervalValue.doubleValue < 0) return @{@"error": @"sampleInterval must be a finite nonnegative number"};
    double threshold = thresholdValue.doubleValue ?: 0.35;
    double sampleInterval = intervalValue.doubleValue ?: 0.1;

    NSString *action = SpliceKit_jsonString(params[@"action"] ?: @"detect");
    BOOL addMarkers = [action isEqualToString:@"markers"];
    BOOL blade = [action isEqualToString:@"blade"];
    if (!addMarkers && !blade && ![action isEqualToString:@"detect"]) {
        return @{@"error": @"action must be detect, markers, or blade"};
    }

    NSURL *mediaURL = nil;
    __block id sequence = nil;
    if (params[@"fileURL"]) {
        NSString *path = SpliceKit_jsonString(params[@"fileURL"]);
        if (!path.length) return @{@"error": @"fileURL must be a nonempty path"};
        mediaURL = [NSURL fileURLWithPath:path];
    }
    if (!mediaURL || addMarkers || blade) {
        __block id clip = nil;
        __block NSString *selectionError = nil;
        BOOL chooseClip = mediaURL == nil;
        SpliceKit_executeOnMainThread(^{
            sequence = SpliceKit_sceneTimelineSequence(SpliceKit_getActiveTimelineModule());
            if (!sequence) return;
            selectionError = SpliceKit_openEditError(sequence);
            if (!selectionError && chooseClip) clip = SpliceKit_longestSceneClip(sequence);
        });
        if (selectionError) return @{@"error": selectionError};
        if (!mediaURL) {
            BOOL timedOut = NO;
            NSString *url = SpliceKit_getMediaURLForClipWithTimeoutStatus(clip, &timedOut);
            if (timedOut) return @{@"error": @"Timed out finding the clip's media file"};
            if (url) mediaURL = [NSURL URLWithString:url];
        }
    }
    if (!mediaURL.isFileURL) return @{@"error": @"No media file found. Open a project with media on the timeline."};

    SpliceKit_log(@"Scene detection starting on: %@ (threshold=%.2f, interval=%.2fs)",
                  mediaURL.path, threshold, sampleInterval);

    double duration = 0;
    int sampledFrames = 0;
    NSString *errorMessage = nil;
    NSArray<NSDictionary *> *sceneChanges = SpliceKit_analyzeSceneChanges(
        mediaURL, threshold, sampleInterval, &duration, &sampledFrames, &errorMessage);
    if (!sceneChanges) return @{@"error": errorMessage ?: @"Scene detection failed"};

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

    if (blade) {
        NSMutableArray *times = [NSMutableArray arrayWithCapacity:sceneChanges.count];
        for (NSDictionary *change in sceneChanges) [times addObject:change[@"time"]];
        __block NSDictionary *bladeResult = nil;
        SpliceKit_executeOnMainThread(^{
            if (SpliceKit_sceneTimelineSequence(SpliceKit_getActiveTimelineModule()) != sequence) {
                bladeResult = @{@"error": @"The active project changed during scene detection"};
                return;
            }
            bladeResult = SpliceKit_handleBladeAtTimes(@{@"times": times});
        });
        result[@"applied"] = bladeResult[@"applied"] ?: @0;
        if (bladeResult[@"undoSteps"]) result[@"undoSteps"] = bladeResult[@"undoSteps"];
        if (bladeResult[@"error"]) {
            // A string error would replace the whole result in the RPC wrapper.
            result[@"error"] = @{@"code": @(-32000), @"message": bladeResult[@"error"]};
        }
    } else if (addMarkers) {
        NSUInteger applied = 0;
        if (sceneChanges.count > 0) {
            if (!sequence) return @{@"error": @"No active timeline. Open a project first."};
            NSString *error = SpliceKit_addSceneMarkers(sceneChanges, sequence, &applied);
            if (error) return @{@"error": error};
        }
        result[@"applied"] = @(applied);
        if (applied < sceneChanges.count) result[@"skipped"] = @(sceneChanges.count - applied);
    }

    return result;
}
