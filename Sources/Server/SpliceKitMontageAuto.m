//
//  SpliceKitMontageAuto.m
//  Collects clips, fits song timing and plans automatic montages.
//

#import "SpliceKitMontageInternal.h"

static NSDictionary *SpliceKit_collectAutomaticMontageClips(NSString *eventName,
    NSMutableArray *__strong *analyzedClipsOut) {
    // Step 1: Analyze clips from library
    id libs = SpliceKit_activeLibraries();
    if (![libs isKindOfClass:[NSArray class]] || [(NSArray *)libs count] == 0) {
        return @{@"error": @"No active library"};
    }

    id library = [(NSArray *)libs firstObject];
    SEL eventsSel = NSSelectorFromString(@"events");
    if (![library respondsToSelector:eventsSel]) {
        return @{@"error": @"Library does not respond to events"};
    }
    id events = ((id (*)(id, SEL))objc_msgSend)(library, eventsSel);
    if (![events isKindOfClass:[NSArray class]] || [(NSArray *)events count] == 0) {
        return @{@"error": @"No events in library"};
    }

    NSMutableArray *analyzedClips = [NSMutableArray array];
    for (id event in (NSArray *)events) {
        NSString *evName = @"";
        if ([event respondsToSelector:@selector(displayName)])
            evName = ((id (*)(id, SEL))objc_msgSend)(event, @selector(displayName)) ?: @"";

        if (eventName.length > 0 &&
            ![[evName lowercaseString] containsString:[eventName lowercaseString]]) {
            continue;
        }

        id clips = nil;
        SEL displayClipsSel = NSSelectorFromString(@"displayOwnedClips");
        SEL ownedClipsSel = NSSelectorFromString(@"ownedClips");
        if ([event respondsToSelector:displayClipsSel]) {
            clips = ((id (*)(id, SEL))objc_msgSend)(event, displayClipsSel);
        } else if ([event respondsToSelector:ownedClipsSel]) {
            clips = ((id (*)(id, SEL))objc_msgSend)(event, ownedClipsSel);
        }
        if (clips && [clips isKindOfClass:[NSSet class]])
            clips = [(NSSet *)clips allObjects];
        if (![clips isKindOfClass:[NSArray class]]) continue;

        for (id clip in (NSArray *)clips) {
            @autoreleasepool {
                NSMutableDictionary *info = [NSMutableDictionary dictionary];

                NSString *clipName = @"";
                if ([clip respondsToSelector:@selector(displayName)])
                    clipName = ((id (*)(id, SEL))objc_msgSend)(clip, @selector(displayName)) ?: @"";
                info[@"name"] = clipName;

                double durationSec = 0;
                if ([clip respondsToSelector:@selector(duration)]) {
                    SpliceKit_CMTime d = ((SpliceKit_CMTime (*)(id, SEL))STRET_MSG)(
                        clip, @selector(duration));
                    durationSec = SpliceKit_cmtimeToSeconds(d);
                }
                info[@"durationSeconds"] = @(durationSec);

                BOOL hasVideo = NO;
                SEL hasVideoSel = NSSelectorFromString(@"hasVideo");
                if ([clip respondsToSelector:hasVideoSel])
                    hasVideo = ((BOOL (*)(id, SEL))objc_msgSend)(clip, hasVideoSel);

                double score = hasVideo ? (10.0 + MIN(durationSec, 30.0)) : 3.0;
                info[@"score"] = @(score);

                NSString *h = SpliceKit_storeHandle(clip);
                info[@"handle"] = h;

                [analyzedClips addObject:info];
            }
        }
    }

    if (analyzedClips.count == 0) {
        return @{@"error": @"No clips found in library/event for montage"};
    }

    [analyzedClips sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [b[@"score"] compare:a[@"score"]];
    }];

    *analyzedClipsOut = analyzedClips;
    return nil;
}

static NSDictionary *SpliceKit_fitAutomaticMontageMusic(SpliceKit_AutoMontage *montage,
    NSArray *analyzedClips, NSString *songHandle, NSString *songUID) {
    NSString *style = montage->style;

    // Calculate total clip duration for song fitting
    double totalClipDuration = 0;
    for (NSDictionary *c in analyzedClips) {
        totalClipDuration += [c[@"durationSeconds"] doubleValue];
    }
    double montageDuration = MIN(totalClipDuration, 120.0);
    if (montageDuration < 5.0) montageDuration = 30.0;

    // Step 2: Get timing from song
    id song = nil;
    if (songHandle) {
        song = SpliceKit_resolveHandle(songHandle);
    }
    if (!song && songUID) {
        id fmLibrary = SpliceKit_getFlexMusicLibrary();
        if (fmLibrary) {
            SEL forUIDSel = NSSelectorFromString(@"songForUID:");
            if ([fmLibrary respondsToSelector:forUIDSel]) {
                song = ((id (*)(id, SEL, id))objc_msgSend)(fmLibrary, forUIDSel, songUID);
            }
        }
    }
    if (!song) {
        return @{@"error": @"Song not found for montage"};
    }

    SpliceKit_CMTime durTime = SpliceKit_cmtimeFromSeconds(montageDuration);

    id rendition = nil;
    id options = @{};
    Class ffFlexObj = objc_getClass("FFAnchoredFlexMusicObject");
    if (ffFlexObj) {
        SEL optSel = NSSelectorFromString(@"optionsForDuration:");
        if ([ffFlexObj respondsToSelector:optSel]) {
            options = ((id (*)(id, SEL, SpliceKit_CMTime))objc_msgSend)(
                (id)ffFlexObj, optSel, durTime) ?: @{};
        }
    }
    SEL rendSel = NSSelectorFromString(@"renditionForDuration:withOptions:");
    if ([song respondsToSelector:rendSel]) {
        rendition = ((id (*)(id, SEL, SpliceKit_CMTime, id))objc_msgSend)(
            song, rendSel, durTime, options);
    }
    if (!rendition) {
        SEL rendSel2 = NSSelectorFromString(@"renditionForDuration:");
        if ([song respondsToSelector:rendSel2]) {
            rendition = ((id (*)(id, SEL, SpliceKit_CMTime))objc_msgSend)(
                song, rendSel2, durTime);
        }
    }
    if (!rendition) {
        return @{@"error": @"Could not get song rendition for montage"};
    }

    // Get actual fitted duration
    double fittedDuration = montageDuration;
    SEL rendDurSel = NSSelectorFromString(@"duration");
    if ([rendition respondsToSelector:rendDurSel]) {
        SpliceKit_CMTime rd = ((SpliceKit_CMTime (*)(id, SEL))STRET_MSG)(rendition, rendDurSel);
        fittedDuration = SpliceKit_cmtimeToSeconds(rd);
        if (fittedDuration > 0) montageDuration = fittedDuration;
    }

    // Extract timing
    NSString *barId = SpliceKit_flexMusicConstant("FMTimedMetadataIdentifierBar");
    NSString *beatId = SpliceKit_flexMusicConstant("FMTimedMetadataIdentifierBeat");
    SEL timedMetaSel = NSSelectorFromString(@"timedMetadataItemsWithIdentifier:");
    BOOL hasTimedMeta = [rendition respondsToSelector:timedMetaSel];

    NSArray *(^extractTimesAuto)(NSString *) = ^NSArray *(NSString *identifier) {
        if (!identifier || !hasTimedMeta) return @[];
        id items = ((id (*)(id, SEL, id))objc_msgSend)(rendition, timedMetaSel, identifier);
        if (![items isKindOfClass:[NSArray class]]) return @[];
        NSMutableArray *times = [NSMutableArray array];
        [times addObject:@(0.0)];
        for (id item in (NSArray *)items) {
            SEL timeSel = NSSelectorFromString(@"time");
            if ([item respondsToSelector:timeSel]) {
                SpliceKit_CMTime t = ((SpliceKit_CMTime (*)(id, SEL))STRET_MSG)(item, timeSel);
                double sec = SpliceKit_cmtimeToSeconds(t);
                if (sec > 0 && sec < montageDuration) [times addObject:@(sec)];
            }
        }
        [times addObject:@(montageDuration)];
        return times;
    };

    NSArray *barTimes = extractTimesAuto(barId);
    NSArray *beatTimes = extractTimesAuto(beatId);
    NSArray *cutPoints = [style isEqualToString:@"beat"] ? beatTimes : barTimes;

    // If we got no timing data, create evenly spaced cuts
    if (cutPoints.count < 2) {
        NSMutableArray *evenCuts = [NSMutableArray array];
        double interval = montageDuration / MAX(analyzedClips.count, 4);
        for (double t = 0; t <= montageDuration; t += interval) {
            [evenCuts addObject:@(t)];
        }
        if ([[evenCuts lastObject] doubleValue] < montageDuration - 0.5) {
            [evenCuts addObject:@(montageDuration)];
        }
        cutPoints = evenCuts;
    }

    montage->rendition = rendition;
    montage->montageDuration = montageDuration;
    montage->cutPoints = cutPoints;
    return nil;
}

static NSDictionary *SpliceKit_planAutomaticMontage(SpliceKit_AutoMontage *montage, NSArray *analyzedClips) {
    NSArray *cutPoints = montage->cutPoints;

    // Step 3: Plan the edit
    NSArray *sortedCuts = [cutPoints sortedArrayUsingSelector:@selector(compare:)];
    NSMutableArray *editPlan = [NSMutableArray array];
    NSMutableSet *usedHandles = [NSMutableSet set];

    NSArray *sortedClips = [analyzedClips sortedArrayUsingComparator:
        ^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
            return [b[@"score"] compare:a[@"score"]];
        }];

    NSUInteger nextClipIndex = 0;
    NSUInteger reuseIndex = 0;
    for (NSUInteger i = 0; i < sortedCuts.count - 1; i++) {
        double segStart = [sortedCuts[i] doubleValue];
        double segEnd = [sortedCuts[i + 1] doubleValue];
        double segDuration = segEnd - segStart;
        if (segDuration <= 0.01) continue;

        NSDictionary *chosenClip = SpliceKit_nextMontageClip(sortedClips, usedHandles, &nextClipIndex, &reuseIndex);

        double clipDur = [chosenClip[@"durationSeconds"] doubleValue];
        double inPt = 0;
        if (clipDur > segDuration) {
            inPt = (clipDur - segDuration) / 2.0;
        }

        [editPlan addObject:@{
            @"clipHandle": chosenClip[@"handle"] ?: @"",
            @"clipName": chosenClip[@"name"] ?: @"",
            @"inSeconds": @(inPt),
            @"outSeconds": @(inPt + MIN(clipDur, segDuration)),
            @"timelineStartSeconds": @(segStart),
            @"durationSeconds": @(segDuration)
        }];
    }

    if (editPlan.count == 0) {
        return @{@"error": @"Edit plan is empty - not enough cut points or clips"};
    }

    montage->sortedCuts = sortedCuts;
    montage->editPlan = editPlan;
    return nil;
}

// ---------- 9. montage.auto ----------
NSDictionary *SpliceKit_handleMontageAuto(NSDictionary *params) {
    NSString *songUID = params[@"songUID"];
    NSString *songHandle = params[@"songHandle"];
    NSString *eventName = params[@"eventName"];
    NSString *style = params[@"style"] ?: @"bar";
    NSString *projectName = params[@"projectName"] ?: @"Auto Montage";

    if (!songUID && !songHandle) return @{@"error": @"songUID or songHandle parameter required"};

    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            SpliceKit_AutoMontage montage = { .style = style, .projectName = projectName };
            NSMutableArray *analyzedClips = nil;
            result = SpliceKit_collectAutomaticMontageClips(eventName, &analyzedClips);
            if (result) return;

            result = SpliceKit_fitAutomaticMontageMusic(&montage, analyzedClips, songHandle, songUID);
            if (result) return;

            result = SpliceKit_planAutomaticMontage(&montage, analyzedClips);
            if (result) return;

            SpliceKit_writeAutomaticMontage(&montage, &result);
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result ?: @{@"error": @"Failed to create auto montage"};
}
