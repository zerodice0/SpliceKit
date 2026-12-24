//
//  SpliceKitMontage.m
//  montage.* handlers.
//

#import "SpliceKitServerInternal.h"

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
static NSDictionary *SpliceKit_nextMontageClip(NSArray *sortedClips, NSMutableSet *usedHandles,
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
    NSString *style = params[@"style"] ?: @"bar";
    NSNumber *totalDurationNum = params[@"totalDuration"];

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

    double totalDuration = totalDurationNum ? [totalDurationNum doubleValue] :
        [[cutPoints lastObject] doubleValue];

    // Sort cut points
    NSArray *sortedCuts = [cutPoints sortedArrayUsingSelector:@selector(compare:)];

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

// ---------- 8. montage.assemble ----------
NSDictionary *SpliceKit_handleMontageAssemble(NSDictionary *params) {
    NSArray *editPlan = params[@"editPlan"];
    NSString *projectName = params[@"projectName"] ?: @"SpliceKit Montage";
    NSString *songFile = params[@"songFile"];

    if (!editPlan || ![editPlan isKindOfClass:[NSArray class]] || editPlan.count == 0) {
        return @{@"error": @"editPlan array parameter required"};
    }

    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            // Collect unique media files from clip handles
            NSMutableDictionary *mediaResources = [NSMutableDictionary dictionary];
            NSMutableArray *spineClips = [NSMutableArray array];

            int resourceIndex = 100; // Start at 100 to avoid ID collision with format
            for (NSDictionary *entry in editPlan) {
                NSString *resourceId = nil;
                NSString *mediaURL = entry[@"mediaURL"] ?: @"";
                NSString *clipName = entry[@"clipName"] ?: @"Clip";

                // Deduplicate resources by media URL
                if (mediaURL.length > 0 && mediaResources[mediaURL]) {
                    resourceId = mediaResources[mediaURL][@"id"];
                } else {
                    resourceId = [NSString stringWithFormat:@"r%d", ++resourceIndex];
                    if (mediaURL.length > 0) {
                        mediaResources[mediaURL] = @{@"id": resourceId, @"url": mediaURL};
                    }
                }

                double inSec = [entry[@"inSeconds"] doubleValue];
                double durSec = [entry[@"durationSeconds"] doubleValue];
                double tlStart = [entry[@"timelineStartSeconds"] doubleValue];

                [spineClips addObject:@{
                    @"resourceId": resourceId ?: @"r0",
                    @"name": clipName,
                    @"inSeconds": @(inSec),
                    @"durationSeconds": @(durSec),
                    @"timelineStartSeconds": @(tlStart),
                    @"mediaURL": mediaURL
                }];
            }

            // Build FCPXML 1.14 document (DTD-compliant, modeled after FCP's own export)
            NSString *uid = [[[NSUUID UUID] UUIDString] substringToIndex:8];
            NSString *fmtId = [NSString stringWithFormat:@"fmt_%@", uid];

            NSMutableString *xml = [NSMutableString string];
            [xml appendString:@"<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"];
            [xml appendString:@"<!DOCTYPE fcpxml>\n\n"];
            [xml appendString:@"<fcpxml version=\"1.14\">\n"];
            [xml appendString:@"    <resources>\n"];
            [xml appendFormat:@"        <format id=\"%@\" name=\"FFVideoFormat1080p24\" "
                                @"frameDuration=\"100/2400s\" width=\"1920\" height=\"1080\"/>\n", fmtId];

            // Assets with media-rep children (required by DTD)
            for (NSString *urlKey in mediaResources) {
                NSDictionary *res = mediaResources[urlKey];
                [xml appendFormat:@"        <asset id=\"%@\" name=\"%@\" hasVideo=\"1\" "
                    @"format=\"%@\" hasAudio=\"1\" videoSources=\"1\" "
                    @"audioSources=\"1\" audioChannels=\"2\" audioRate=\"44100\">\n",
                    res[@"id"], res[@"id"], fmtId];
                [xml appendFormat:@"            <media-rep kind=\"original-media\" src=\"%@\"/>\n",
                    res[@"url"]];
                [xml appendString:@"        </asset>\n"];
            }

            if (songFile.length > 0) {
                NSURL *songURL = [NSURL fileURLWithPath:songFile];
                [xml appendString:@"        <asset id=\"song_audio\" name=\"Music\" "
                    @"hasAudio=\"1\" audioSources=\"1\" audioChannels=\"2\" "
                    @"audioRate=\"44100\">\n"];
                [xml appendFormat:@"            <media-rep kind=\"original-media\" src=\"%@\"/>\n",
                    [songURL absoluteString]];
                [xml appendString:@"        </asset>\n"];
            }

            [xml appendString:@"    </resources>\n"];
            [xml appendString:@"    <library>\n"];
            [xml appendFormat:@"        <event name=\"Montage\">\n"];

            NSString *escapedProject = [[projectName
                stringByReplacingOccurrencesOfString:@"&" withString:@"&amp;"]
                stringByReplacingOccurrencesOfString:@"\"" withString:@"&quot;"];
            [xml appendFormat:@"            <project name=\"%@\">\n", escapedProject];

            // Calculate total duration
            double totalDuration = 0;
            for (NSDictionary *clip in spineClips) {
                double end = [clip[@"timelineStartSeconds"] doubleValue] +
                             [clip[@"durationSeconds"] doubleValue];
                if (end > totalDuration) totalDuration = end;
            }
            int totalFrames = (int)(totalDuration * 2400 / 100); // 24fps = 100/2400s per frame

            [xml appendFormat:@"                <sequence format=\"%@\" "
                @"duration=\"%d00/2400s\" tcStart=\"0s\" tcFormat=\"NDF\" "
                @"audioLayout=\"stereo\" audioRate=\"48k\">\n", fmtId, totalFrames];
            [xml appendString:@"                    <spine>\n"];

            // Add clips to spine — first clip gets the connected song audio
            int offsetFrames = 0;
            for (NSUInteger i = 0; i < spineClips.count; i++) {
                NSDictionary *clip = spineClips[i];
                double durSec = [clip[@"durationSeconds"] doubleValue];
                double inSec = [clip[@"inSeconds"] doubleValue];

                int durFrames = MAX(1, (int)(durSec * 2400 / 100));
                int inFrames = (int)(inSec * 2400 / 100);

                NSString *name = clip[@"name"];
                NSString *escapedName = [[name stringByReplacingOccurrencesOfString:@"&" withString:@"&amp;"]
                    stringByReplacingOccurrencesOfString:@"\"" withString:@"&quot;"];
                escapedName = [escapedName stringByReplacingOccurrencesOfString:@"<" withString:@"&lt;"];

                BOOL hasMedia = [clip[@"mediaURL"] length] > 0;
                BOOL isFirst = (i == 0);
                BOOL needsSongChild = isFirst && songFile.length > 0;

                if (hasMedia) {
                    if (needsSongChild) {
                        // First clip — open tag, add connected song, close tag
                        [xml appendFormat:@"                        <asset-clip ref=\"%@\" "
                            @"name=\"%@\" offset=\"%d00/2400s\" "
                            @"duration=\"%d00/2400s\" start=\"%d00/2400s\">\n",
                            clip[@"resourceId"], escapedName, offsetFrames,
                            durFrames, inFrames];
                        // Connected song audio on lane -1
                        [xml appendFormat:@"                            <asset-clip ref=\"song_audio\" "
                            @"lane=\"-1\" name=\"Music\" offset=\"0s\" "
                            @"duration=\"%d00/2400s\" start=\"0s\"/>\n", totalFrames];
                        [xml appendString:@"                        </asset-clip>\n"];
                    } else {
                        [xml appendFormat:@"                        <asset-clip ref=\"%@\" "
                            @"name=\"%@\" offset=\"%d00/2400s\" "
                            @"duration=\"%d00/2400s\" start=\"%d00/2400s\"/>\n",
                            clip[@"resourceId"], escapedName, offsetFrames,
                            durFrames, inFrames];
                    }
                } else {
                    if (needsSongChild) {
                        [xml appendFormat:@"                        <gap name=\"%@\" "
                            @"offset=\"%d00/2400s\" duration=\"%d00/2400s\">\n",
                            escapedName, offsetFrames, durFrames];
                        [xml appendFormat:@"                            <asset-clip ref=\"song_audio\" "
                            @"lane=\"-1\" name=\"Music\" offset=\"0s\" "
                            @"duration=\"%d00/2400s\" start=\"0s\"/>\n", totalFrames];
                        [xml appendString:@"                        </gap>\n"];
                    } else {
                        [xml appendFormat:@"                        <gap name=\"%@\" "
                            @"offset=\"%d00/2400s\" duration=\"%d00/2400s\"/>\n",
                            escapedName, offsetFrames, durFrames];
                    }
                }

                offsetFrames += durFrames;
            }

            [xml appendString:@"                    </spine>\n"];
            [xml appendString:@"                </sequence>\n"];
            [xml appendString:@"            </project>\n"];
            [xml appendString:@"        </event>\n"];
            [xml appendString:@"    </library>\n"];
            [xml appendString:@"</fcpxml>\n"];

            // Write and import FCPXML
            NSString *xmlPath = [NSTemporaryDirectory()
                stringByAppendingPathComponent:@"splicekit_montage.fcpxml"];
            NSData *data = [xml dataUsingEncoding:NSUTF8StringEncoding];
            [data writeToFile:xmlPath atomically:YES];
            NSURL *xmlURL = [NSURL fileURLWithPath:xmlPath];

            // Set result immediately, then dispatch import async (it can show modal progress)
            result = @{
                @"status": @"ok",
                @"projectName": projectName,
                @"clipCount": @(spineClips.count),
                @"totalDurationSeconds": @(totalDuration),
                @"hasSongAudio": @(songFile.length > 0),
                @"fcpxmlPath": xmlPath,
                @"message": @"Montage FCPXML written. Importing..."
            };

            // Import asynchronously on the next run loop iteration
            NSURL *importURL = [xmlURL copy];
            dispatch_async(dispatch_get_main_queue(), ^{
                id app = ((id (*)(id, SEL))objc_msgSend)(
                    objc_getClass("NSApplication"), @selector(sharedApplication));
                id delegate = ((id (*)(id, SEL))objc_msgSend)(app, @selector(delegate));
                SEL openSel = NSSelectorFromString(@"openXMLDocumentWithURL:bundleURL:display:sender:");
                if ([delegate respondsToSelector:openSel]) {
                    ((void (*)(id, SEL, id, id, BOOL, id))objc_msgSend)(
                        delegate, openSel, importURL, nil, YES, nil);
                }
            });
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result ?: @{@"error": @"Failed to assemble montage"};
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
            // Step 1: Analyze clips from library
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
                result = @{@"error": @"No clips found in library/event for montage"};
                return;
            }

            [analyzedClips sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
                return [b[@"score"] compare:a[@"score"]];
            }];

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
                result = @{@"error": @"Song not found for montage"};
                return;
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
                result = @{@"error": @"Could not get song rendition for montage"};
                return;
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
                result = @{@"error": @"Edit plan is empty - not enough cut points or clips"};
                return;
            }

            // Step 4: Render song to temp file
            NSString *tempSongPath = [NSTemporaryDirectory() stringByAppendingPathComponent:
                [NSString stringWithFormat:@"splicekit_montage_song_%@.m4a",
                 [[NSUUID UUID] UUIDString]]];

            SEL compSel = NSSelectorFromString(@"avCompositionWithAudioMix:includeShortenedOutroFadeOut:");
            id composition = nil;
            id audioMix = nil;
            if ([rendition respondsToSelector:compSel]) {
                __unsafe_unretained id mixRef = nil;
                composition = ((id (*)(id, SEL, __unsafe_unretained id *, BOOL))objc_msgSend)(
                    rendition, compSel, &mixRef, YES);
                audioMix = mixRef;
            }
            if (!composition) {
                SEL simpleCompSel = NSSelectorFromString(@"avComposition");
                if ([rendition respondsToSelector:simpleCompSel])
                    composition = ((id (*)(id, SEL))objc_msgSend)(rendition, simpleCompSel);
            }

            BOOL songRendered = NO;
            if (composition) {
                [[NSFileManager defaultManager] removeItemAtPath:tempSongPath error:nil];
                Class exportClass = objc_getClass("AVAssetExportSession");
                SEL exportInitSel = NSSelectorFromString(@"exportSessionWithAsset:presetName:");
                id exportSession = ((id (*)(id, SEL, id, id))objc_msgSend)(
                    (id)exportClass, exportInitSel, composition, @"AVAssetExportPresetAppleM4A");
                if (exportSession) {
                    NSURL *outURL = [NSURL fileURLWithPath:tempSongPath];
                    ((void (*)(id, SEL, id))objc_msgSend)(exportSession,
                        @selector(setOutputURL:), outURL);
                    ((void (*)(id, SEL, id))objc_msgSend)(exportSession,
                        NSSelectorFromString(@"setOutputFileType:"), @"com.apple.m4a-audio");
                    if (audioMix) {
                        ((void (*)(id, SEL, id))objc_msgSend)(exportSession,
                            NSSelectorFromString(@"setAudioMix:"), audioMix);
                    }
                    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
                    __block BOOL expOK = NO;
                    ((void (*)(id, SEL, void(^)(void)))objc_msgSend)(exportSession,
                        NSSelectorFromString(@"exportAsynchronouslyWithCompletionHandler:"),
                        ^{
                            NSInteger status = ((NSInteger (*)(id, SEL))objc_msgSend)(
                                exportSession, NSSelectorFromString(@"status"));
                            expOK = (status == 3);
                            dispatch_semaphore_signal(sem);
                        });
                    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC));
                    songRendered = expOK;
                }
            }

            // Step 5: Assemble montage via FCPXML
            NSMutableDictionary *mediaResources = [NSMutableDictionary dictionary];
            NSMutableArray *spineClips = [NSMutableArray array];
            int resIdx = 100;

            for (NSDictionary *entry in editPlan) {
                NSString *clipHandle = entry[@"clipHandle"];
                id clip = clipHandle ? SpliceKit_resolveHandle(clipHandle) : nil;
                NSString *mediaURL = @"";

                if (clip) {
                    NSString *resolved = SpliceKit_getMediaURLForClip(clip);
                    if (resolved) mediaURL = resolved;
                }

                NSString *resId = nil;
                if (mediaURL.length > 0 && mediaResources[mediaURL]) {
                    resId = mediaResources[mediaURL][@"id"];
                } else if (mediaURL.length > 0) {
                    resId = [NSString stringWithFormat:@"r%d", ++resIdx];
                    mediaResources[mediaURL] = @{@"id": resId, @"url": mediaURL};
                }

                [spineClips addObject:@{
                    @"resourceId": resId ?: @"r0",
                    @"name": entry[@"clipName"] ?: @"Clip",
                    @"inSeconds": entry[@"inSeconds"] ?: @0,
                    @"durationSeconds": entry[@"durationSeconds"] ?: @0,
                    @"timelineStartSeconds": entry[@"timelineStartSeconds"] ?: @0,
                    @"mediaURL": mediaURL
                }];
            }

            // Build DTD-compliant FCPXML 1.14
            NSString *uid = [[[NSUUID UUID] UUIDString] substringToIndex:8];
            NSString *fmtId = [NSString stringWithFormat:@"fmt_%@", uid];

            NSMutableString *xml = [NSMutableString string];
            [xml appendString:@"<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"];
            [xml appendString:@"<!DOCTYPE fcpxml>\n\n"];
            [xml appendString:@"<fcpxml version=\"1.14\">\n"];
            [xml appendString:@"    <resources>\n"];
            [xml appendFormat:@"        <format id=\"%@\" name=\"FFVideoFormat1080p24\" "
                                @"frameDuration=\"100/2400s\" width=\"1920\" height=\"1080\"/>\n", fmtId];
            for (NSString *urlKey in mediaResources) {
                NSDictionary *res = mediaResources[urlKey];
                [xml appendFormat:@"        <asset id=\"%@\" name=\"%@\" hasVideo=\"1\" "
                    @"format=\"%@\" hasAudio=\"1\" videoSources=\"1\" "
                    @"audioSources=\"1\" audioChannels=\"2\" audioRate=\"44100\">\n",
                    res[@"id"], res[@"id"], fmtId];
                [xml appendFormat:@"            <media-rep kind=\"original-media\" src=\"%@\"/>\n",
                    res[@"url"]];
                [xml appendString:@"        </asset>\n"];
            }
            if (songRendered) {
                NSURL *songURL = [NSURL fileURLWithPath:tempSongPath];
                [xml appendString:@"        <asset id=\"song_audio\" name=\"Music\" "
                    @"hasAudio=\"1\" audioSources=\"1\" audioChannels=\"2\" "
                    @"audioRate=\"44100\">\n"];
                [xml appendFormat:@"            <media-rep kind=\"original-media\" src=\"%@\"/>\n",
                    [songURL absoluteString]];
                [xml appendString:@"        </asset>\n"];
            }
            [xml appendString:@"    </resources>\n"];

            int totalFrames = (int)(montageDuration * 2400 / 100);
            NSString *escapedProject = [[projectName
                stringByReplacingOccurrencesOfString:@"&" withString:@"&amp;"]
                stringByReplacingOccurrencesOfString:@"\"" withString:@"&quot;"];

            [xml appendString:@"    <library>\n"];
            [xml appendFormat:@"        <event name=\"Montage\">\n"];
            [xml appendFormat:@"            <project name=\"%@\">\n", escapedProject];
            [xml appendFormat:@"                <sequence format=\"%@\" "
                @"duration=\"%d00/2400s\" tcStart=\"0s\" tcFormat=\"NDF\" "
                @"audioLayout=\"stereo\" audioRate=\"48k\">\n", fmtId, totalFrames];
            [xml appendString:@"                    <spine>\n"];

            int offsetFrames = 0;
            for (NSUInteger i = 0; i < spineClips.count; i++) {
                NSDictionary *sc = spineClips[i];
                double dur = [sc[@"durationSeconds"] doubleValue];
                double inSec = [sc[@"inSeconds"] doubleValue];

                int durFrames = MAX(1, (int)(dur * 2400 / 100));
                int inFrames = (int)(inSec * 2400 / 100);
                NSString *name = sc[@"name"];
                NSString *escaped = [[name stringByReplacingOccurrencesOfString:@"&" withString:@"&amp;"]
                    stringByReplacingOccurrencesOfString:@"\"" withString:@"&quot;"];
                escaped = [escaped stringByReplacingOccurrencesOfString:@"<" withString:@"&lt;"];

                BOOL hasMedia = [sc[@"mediaURL"] length] > 0;
                BOOL needsSong = (i == 0) && songRendered;

                if (hasMedia) {
                    if (needsSong) {
                        [xml appendFormat:@"                        <asset-clip ref=\"%@\" "
                            @"name=\"%@\" offset=\"%d00/2400s\" "
                            @"duration=\"%d00/2400s\" start=\"%d00/2400s\">\n",
                            sc[@"resourceId"], escaped, offsetFrames, durFrames, inFrames];
                        [xml appendFormat:@"                            <asset-clip ref=\"song_audio\" "
                            @"lane=\"-1\" name=\"Music\" offset=\"0s\" "
                            @"duration=\"%d00/2400s\" start=\"0s\"/>\n", totalFrames];
                        [xml appendString:@"                        </asset-clip>\n"];
                    } else {
                        [xml appendFormat:@"                        <asset-clip ref=\"%@\" "
                            @"name=\"%@\" offset=\"%d00/2400s\" "
                            @"duration=\"%d00/2400s\" start=\"%d00/2400s\"/>\n",
                            sc[@"resourceId"], escaped, offsetFrames, durFrames, inFrames];
                    }
                } else {
                    if (needsSong) {
                        [xml appendFormat:@"                        <gap name=\"%@\" "
                            @"offset=\"%d00/2400s\" duration=\"%d00/2400s\">\n",
                            escaped, offsetFrames, durFrames];
                        [xml appendFormat:@"                            <asset-clip ref=\"song_audio\" "
                            @"lane=\"-1\" name=\"Music\" offset=\"0s\" "
                            @"duration=\"%d00/2400s\" start=\"0s\"/>\n", totalFrames];
                        [xml appendString:@"                        </gap>\n"];
                    } else {
                        [xml appendFormat:@"                        <gap name=\"%@\" "
                            @"offset=\"%d00/2400s\" duration=\"%d00/2400s\"/>\n",
                            escaped, offsetFrames, durFrames];
                    }
                }
                offsetFrames += durFrames;
            }

            [xml appendString:@"                    </spine>\n"];
            [xml appendString:@"                </sequence>\n"];
            [xml appendString:@"            </project>\n"];
            [xml appendString:@"        </event>\n"];
            [xml appendString:@"    </library>\n"];
            [xml appendString:@"</fcpxml>\n"];

            NSString *xmlPath = [NSTemporaryDirectory()
                stringByAppendingPathComponent:@"splicekit_montage_auto.fcpxml"];
            NSData *data = [xml dataUsingEncoding:NSUTF8StringEncoding];
            [data writeToFile:xmlPath atomically:YES];
            NSURL *xmlURL = [NSURL fileURLWithPath:xmlPath];

            result = @{
                @"status": @"ok",
                @"projectName": projectName,
                @"clipCount": @(spineClips.count),
                @"totalDurationSeconds": @(montageDuration),
                @"songRendered": @(songRendered),
                @"style": style,
                @"cutPoints": @(sortedCuts.count),
                @"fcpxmlPath": xmlPath,
                @"message": @"Auto montage FCPXML written. Importing..."
            };

            NSURL *importURL = [xmlURL copy];
            dispatch_async(dispatch_get_main_queue(), ^{
                id app = ((id (*)(id, SEL))objc_msgSend)(
                    objc_getClass("NSApplication"), @selector(sharedApplication));
                id delegate = ((id (*)(id, SEL))objc_msgSend)(app, @selector(delegate));
                SEL openSel = NSSelectorFromString(@"openXMLDocumentWithURL:bundleURL:display:sender:");
                if ([delegate respondsToSelector:openSel]) {
                    ((void (*)(id, SEL, id, id, BOOL, id))objc_msgSend)(
                        delegate, openSel, importURL, nil, YES, nil);
                }
            });
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result ?: @{@"error": @"Failed to create auto montage"};
}
