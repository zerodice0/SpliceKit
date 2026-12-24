//
//  SpliceKitMontage.m
//  Analyzes library clips and plans montage segments.
//

#import "SpliceKitMontageInternal.h"
#import "SpliceKitFlexMusicInternal.h"

// ---------- 6. montage.analyzeClips ----------
NSDictionary *SpliceKit_handleMontageAnalyze(NSDictionary *params) {
    NSString *eventFilter = params[@"eventName"];

    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            // Get clips from library events
            id libs = SpliceKit_activeLibraries();
            if (![libs isKindOfClass:[NSArray class]] || [(NSArray *)libs count] == 0) {
                result = @{@"error": @"No active library"};
                return;
            }

            id library = [(NSArray *)libs firstObject];
            SEL eventsSel = NSSelectorFromString(@"events");
            if (![library respondsToSelector:eventsSel]) {
                result = @{@"error": @"Library does not respond to events"};
                return;
            }
            id events = ((id (*)(id, SEL))objc_msgSend)(library, eventsSel);
            if (![events isKindOfClass:[NSArray class]] || [(NSArray *)events count] == 0) {
                result = @{@"error": @"No events in library"};
                return;
            }

            NSMutableArray *analyzedClips = [NSMutableArray array];
            NSInteger clipIndex = 0;

            for (id event in (NSArray *)events) {
                NSString *eventName = @"";
                if ([event respondsToSelector:@selector(displayName)])
                    eventName = ((id (*)(id, SEL))objc_msgSend)(event, @selector(displayName)) ?: @"";

                // Filter by event name if specified
                if (eventFilter.length > 0 &&
                    ![[eventName lowercaseString] containsString:[eventFilter lowercaseString]]) {
                    continue;
                }

                // Get clips from event (same logic as browser.listClips)
                id clips = nil;
                SEL displayClipsSel = NSSelectorFromString(@"displayOwnedClips");
                SEL ownedClipsSel = NSSelectorFromString(@"ownedClips");
                SEL childItemsSel = NSSelectorFromString(@"childItems");
                SEL itemsSel = NSSelectorFromString(@"items");

                if ([event respondsToSelector:displayClipsSel]) {
                    clips = ((id (*)(id, SEL))objc_msgSend)(event, displayClipsSel);
                } else if ([event respondsToSelector:ownedClipsSel]) {
                    clips = ((id (*)(id, SEL))objc_msgSend)(event, ownedClipsSel);
                } else if ([event respondsToSelector:childItemsSel]) {
                    clips = ((id (*)(id, SEL))objc_msgSend)(event, childItemsSel);
                } else if ([event respondsToSelector:itemsSel]) {
                    clips = ((id (*)(id, SEL))objc_msgSend)(event, itemsSel);
                }

                if (clips && [clips isKindOfClass:[NSSet class]]) {
                    clips = [(NSSet *)clips allObjects];
                }
                if (![clips isKindOfClass:[NSArray class]]) continue;

                for (id clip in (NSArray *)clips) {
                    @autoreleasepool {
                        NSMutableDictionary *info = [NSMutableDictionary dictionary];
                        info[@"index"] = @(clipIndex++);
                        info[@"event"] = eventName;

                        NSString *className = NSStringFromClass([clip class]);
                        info[@"class"] = className;

                        // Name
                        NSString *clipName = @"";
                        if ([clip respondsToSelector:@selector(displayName)]) {
                            clipName = ((id (*)(id, SEL))objc_msgSend)(clip, @selector(displayName)) ?: @"";
                        }
                        info[@"name"] = clipName;

                        // Duration
                        double durationSec = 0;
                        if ([clip respondsToSelector:@selector(duration)]) {
                            SpliceKit_CMTime d = ((SpliceKit_CMTime (*)(id, SEL))STRET_MSG)(
                                clip, @selector(duration));
                            durationSec = SpliceKit_cmtimeToSeconds(d);
                            info[@"duration"] = SpliceKit_serializeCMTime(d);
                            info[@"durationSeconds"] = @(durationSec);
                        }

                        // Determine media type from class name
                        NSString *mediaType = @"unknown";
                        if ([className containsString:@"Photo"] || [className containsString:@"Image"] ||
                            [className containsString:@"Still"]) {
                            mediaType = @"photo";
                        } else if ([className containsString:@"Audio"] || [className containsString:@"Sound"]) {
                            mediaType = @"audio";
                        } else if ([className containsString:@"Video"] || [className containsString:@"Media"] ||
                                   [className containsString:@"Asset"] || [className containsString:@"Clip"]) {
                            mediaType = @"video";
                        }
                        // Check for hasVideo / hasAudio properties
                        SEL hasVideoSel = NSSelectorFromString(@"hasVideo");
                        SEL hasAudioSel = NSSelectorFromString(@"hasAudio");
                        BOOL hasVideo = NO, hasAudio = NO;
                        if ([clip respondsToSelector:hasVideoSel]) {
                            hasVideo = ((BOOL (*)(id, SEL))objc_msgSend)(clip, hasVideoSel);
                        }
                        if ([clip respondsToSelector:hasAudioSel]) {
                            hasAudio = ((BOOL (*)(id, SEL))objc_msgSend)(clip, hasAudioSel);
                        }
                        if (hasVideo) mediaType = @"video";
                        else if (hasAudio && !hasVideo) mediaType = @"audio";
                        info[@"mediaType"] = mediaType;
                        info[@"hasVideo"] = @(hasVideo);
                        info[@"hasAudio"] = @(hasAudio);

                        // Score: videos > photos > audio; longer clips score higher
                        double score = 0;
                        if ([mediaType isEqualToString:@"video"]) {
                            score = 10.0 + MIN(durationSec, 30.0);
                        } else if ([mediaType isEqualToString:@"photo"]) {
                            score = 5.0;
                        } else if ([mediaType isEqualToString:@"audio"]) {
                            score = 1.0;
                        } else {
                            score = 3.0 + MIN(durationSec, 10.0);
                        }
                        // Bonus for clips with audio (likely have dialogue)
                        if (hasAudio && hasVideo) score += 2.0;
                        info[@"score"] = @(score);

                        // NOTE: Media URL resolution via originalMediaURL deadlocks inside
                        // FCP's hardened runtime. Skip it — clips will use gaps in FCPXML.
                        // The user can provide file paths manually for proper media references.

                        // Store handle
                        NSString *h = SpliceKit_storeHandle(clip);
                        info[@"handle"] = h;

                        [analyzedClips addObject:info];
                    }
                }
            }

            // Sort by score descending
            [analyzedClips sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
                return [b[@"score"] compare:a[@"score"]];
            }];

            result = @{@"clips": analyzedClips, @"count": @(analyzedClips.count)};
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result ?: @{@"error": @"Failed to analyze clips"};
}

// ---------- 7. montage.planEdit ----------
NSDictionary *SpliceKit_nextMontageClip(NSArray *sortedClips, NSMutableSet *usedHandles,
                                                NSUInteger *nextClipIndex, NSUInteger *reuseIndex) {
    while (*nextClipIndex < sortedClips.count) {
        NSDictionary *clip = sortedClips[(*nextClipIndex)++];
        NSString *handle = clip[@"handle"];
        if (handle && ![usedHandles containsObject:handle]) {
            [usedHandles addObject:handle];
            return clip;
        }
    }

    // Reuse rotates through the full score order; only the unused scan resets.
    [usedHandles removeAllObjects];
    *nextClipIndex = 0;
    NSDictionary *clip = sortedClips[(*reuseIndex)++ % sortedClips.count];
    NSString *handle = clip[@"handle"];
    if (handle) [usedHandles addObject:handle];
    return clip;
}

NSDictionary *SpliceKit_handleMontagePlan(NSDictionary *params) {
    NSArray *beats = params[@"beats"];
    NSArray *bars = params[@"bars"];
    NSArray *clips = params[@"clips"];
    NSString *style = SpliceKit_jsonString(params[@"style"] ?: @"bar");
    if (!style) return @{@"error": @"style must be a string"};

    if (!clips || ![clips isKindOfClass:[NSArray class]] || clips.count == 0) {
        return @{@"error": @"clips array parameter required (with handle, duration, score)"};
    }

    // Determine cut points based on style
    NSArray *cutPoints = nil;
    if ([style isEqualToString:@"beat"]) {
        cutPoints = beats;
    } else if ([style isEqualToString:@"section"]) {
        NSArray *sections = params[@"sections"];
        cutPoints = (sections && [sections isKindOfClass:[NSArray class]] && sections.count > 0)
            ? sections : bars;
    } else {
        cutPoints = bars;
    }

    if (!cutPoints || ![cutPoints isKindOfClass:[NSArray class]] || cutPoints.count < 2) {
        return @{@"error": @"Not enough timing data (beats/bars) to plan edit. Need at least 2 cut points."};
    }

    for (id point in cutPoints) {
        NSNumber *seconds = SpliceKit_jsonNumber(point);
        if (!seconds || seconds.doubleValue < 0) {
            return @{@"error": @"Cut points must be finite, nonnegative seconds"};
        }
    }
    NSArray *sortedCuts = [cutPoints sortedArrayUsingSelector:@selector(compare:)];
    double lastCut = [sortedCuts.lastObject doubleValue];
    NSNumber *requested = SpliceKit_jsonNumber(params[@"totalDuration"] ?: @0);
    double totalDuration = requested && requested.doubleValue == 0.0 ? lastCut : requested.doubleValue;
    NSString *durationError = SpliceKit_flexMusicDurationError(totalDuration) ?: SpliceKit_flexMusicDurationError(lastCut);
    if (durationError) return @{@"error": durationError};

    // Sort clips by score descending for assignment
    NSArray *sortedClips = [clips sortedArrayUsingComparator:
        ^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
            return [b[@"score"] compare:a[@"score"]];
        }];

    NSMutableArray *editPlan = [NSMutableArray array];
    NSMutableSet *usedHandles = [NSMutableSet set];
    NSUInteger nextClipIndex = 0;
    NSUInteger reuseIndex = 0;

    for (NSUInteger i = 0; i < sortedCuts.count - 1; i++) {
        double segStart = [sortedCuts[i] doubleValue];
        double segEnd = [sortedCuts[i + 1] doubleValue];
        double segDuration = segEnd - segStart;

        if (segDuration <= 0.01) continue; // skip degenerate segments

        NSDictionary *chosenClip = SpliceKit_nextMontageClip(sortedClips, usedHandles, &nextClipIndex, &reuseIndex);

        double clipDuration = [chosenClip[@"durationSeconds"] doubleValue];
        if (clipDuration <= 0) clipDuration = [chosenClip[@"duration"] doubleValue];

        // Calculate in/out points (center the best part)
        double inPoint = 0;
        double outPoint = segDuration;
        if (clipDuration > segDuration) {
            inPoint = (clipDuration - segDuration) / 2.0;
            outPoint = inPoint + segDuration;
        } else {
            outPoint = MIN(clipDuration, segDuration);
        }

        NSMutableDictionary *entry = [NSMutableDictionary dictionary];
        entry[@"clipHandle"] = chosenClip[@"handle"] ?: @"";
        entry[@"clipName"] = chosenClip[@"name"] ?: @"";
        entry[@"mediaURL"] = chosenClip[@"mediaURL"] ?: @"";
        entry[@"inSeconds"] = @(inPoint);
        entry[@"outSeconds"] = @(outPoint);
        entry[@"timelineStartSeconds"] = @(segStart);
        entry[@"durationSeconds"] = @(segDuration);
        entry[@"segmentIndex"] = @(i);

        [editPlan addObject:entry];
    }

    return @{
        @"editPlan": editPlan,
        @"segmentCount": @(editPlan.count),
        @"totalDurationSeconds": @(totalDuration),
        @"style": style,
        @"cutPointCount": @(sortedCuts.count)
    };
}
