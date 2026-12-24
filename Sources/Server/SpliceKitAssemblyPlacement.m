//
//  SpliceKitAssemblyPlacement.m
//  Creates destination projects and places planned media.
//

#import "SpliceKitAssemblyInternal.h"

id SpliceKit_findSequenceNamedInActiveLibraries(NSString *projectName) {
    if (projectName.length == 0) return nil;

    id libs = SpliceKit_activeLibraries();
    if (![libs isKindOfClass:[NSArray class]]) return nil;

    for (id library in (NSArray *)libs) {
        if (!library) continue;

        id seqSet = nil;
        SEL deepSel = NSSelectorFromString(@"_deepLoadedSequences");
        if ([library respondsToSelector:deepSel]) {
            seqSet = ((id (*)(id, SEL))objc_msgSend)(library, deepSel);
        }
        if (!seqSet) continue;

        id seqArray = nil;
        if ([seqSet respondsToSelector:@selector(allObjects)]) {
            seqArray = ((id (*)(id, SEL))objc_msgSend)(seqSet, @selector(allObjects));
        } else if ([seqSet isKindOfClass:[NSArray class]]) {
            seqArray = seqSet;
        }
        if (![seqArray isKindOfClass:[NSArray class]]) continue;

        // First pass: exact match
        for (id seq in (NSArray *)seqArray) {
            NSString *seqName = nil;
            if ([seq respondsToSelector:@selector(displayName)]) {
                seqName = ((id (*)(id, SEL))objc_msgSend)(seq, @selector(displayName));
            }
            if (seqName && [seqName isEqualToString:projectName]) {
                return seq;
            }
        }
        // Second pass: case-insensitive substring match
        NSString *lowerProjectName = [projectName lowercaseString];
        for (id seq in (NSArray *)seqArray) {
            NSString *seqName = nil;
            if ([seq respondsToSelector:@selector(displayName)]) {
                seqName = ((id (*)(id, SEL))objc_msgSend)(seq, @selector(displayName));
            }
            if (seqName && [[seqName lowercaseString] containsString:lowerProjectName]) {
                return seq;
            }
        }
    }

    return nil;
}

static BOOL SpliceKit_loadSequenceInActiveEditor(id sequence) {
    if (!sequence) return NO;

    id app = ((id (*)(id, SEL))objc_msgSend)(
        objc_getClass("NSApplication"), @selector(sharedApplication));
    id delegate = ((id (*)(id, SEL))objc_msgSend)(app, @selector(delegate));
    if (!delegate) return NO;

    SEL containerSel = @selector(activeEditorContainer);
    if (![delegate respondsToSelector:containerSel]) return NO;
    id editorContainer = ((id (*)(id, SEL))objc_msgSend)(delegate, containerSel);
    if (!editorContainer) return NO;

    SEL loadSel = NSSelectorFromString(@"loadEditorForSequence:");
    if (![editorContainer respondsToSelector:loadSel]) return NO;

    ((void (*)(id, SEL, id))objc_msgSend)(editorContainer, loadSel, sequence);
    return YES;
}

static id SpliceKit_findAssemblyEvent(NSArray *events, NSString *eventName) {
    if (![events isKindOfClass:[NSArray class]] || events.count == 0) return nil;
    if (eventName.length == 0) return events.firstObject;

    NSString *needle = [eventName lowercaseString];
    for (id event in events) {
        NSString *name = SpliceKit_displayNameForItem(event);
        if (name.length > 0 && [[name lowercaseString] containsString:needle]) {
            return event;
        }
    }
    return nil;
}

static NSDictionary *SpliceKit_createNativeProjectSequence(NSString *projectName, id targetEvent) {
    NSMutableDictionary *diag = [NSMutableDictionary dictionary];
    diag[@"ok"] = @NO;

    if (projectName.length == 0) {
        diag[@"error"] = @"Missing project name";
        return diag;
    }
    if (!targetEvent) {
        diag[@"error"] = @"Missing target event for project creation";
        return diag;
    }

    SEL libraryItemSel = NSSelectorFromString(@"libraryItem");
    id eventLibraryItem = [targetEvent respondsToSelector:libraryItemSel]
        ? ((id (*)(id, SEL))objc_msgSend)(targetEvent, libraryItemSel)
        : targetEvent;
    if (!eventLibraryItem) {
        diag[@"error"] = @"Target event does not expose a library item";
        return diag;
    }

    Class projectDocClass = objc_getClass("FFProjectDocument");
    SEL createSel = NSSelectorFromString(@"actionNewProject:name:sequence:actionName:error:");
    if (!projectDocClass || ![(id)projectDocClass respondsToSelector:createSel]) {
        diag[@"error"] = @"FFProjectDocument actionNewProject:name:sequence:actionName:error: unavailable";
        return diag;
    }

    NSError *error = nil;
    id createdProjectClip = ((id (*)(id, SEL, id, id, id, id, NSError **))objc_msgSend)(
        (id)projectDocClass,
        createSel,
        eventLibraryItem,
        projectName,
        nil,
        @"SpliceKit Song Cut",
        &error);
    if (!createdProjectClip) {
        diag[@"error"] = error.localizedDescription ?: @"Native project creation returned nil";
        return diag;
    }

    __block id sequence = nil;
    __block NSTimeInterval nextLookup = 0;
    SpliceKit_spinUntil(4.0, ^BOOL{
        NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
        if (now < nextLookup) return NO;
        nextLookup = now + 0.05; // A lookup can scan all open libraries.
        sequence = SpliceKit_findSequenceNamedInActiveLibraries(projectName);
        return sequence != nil;
    });
    if (!sequence) {
        diag[@"error"] = @"Created the native project clip, but could not resolve the backing sequence";
        diag[@"createdObjectClass"] = NSStringFromClass([createdProjectClip class]) ?: @"";
        return diag;
    }

    BOOL loaded = SpliceKit_loadSequenceInActiveEditor(sequence);
    diag[@"sequence"] = sequence;
    diag[@"sequenceHandle"] = SpliceKit_storeHandle(sequence) ?: @"";
    diag[@"createdObjectClass"] = NSStringFromClass([createdProjectClip class]) ?: @"";
    diag[@"eventName"] = SpliceKit_displayNameForItem(targetEvent) ?: @"";
    diag[@"loaded"] = @(loaded);
    diag[@"ok"] = @(loaded);
    if (!loaded) {
        diag[@"error"] = @"Created project but failed to load it into the active editor";
    }
    return diag;
}

NSDictionary *SpliceKit_buildAssembly(const SpliceKit_AssemblyOptions *options,
    SpliceKit_AssemblyCandidates *candidates, const SpliceKit_AssemblyPlan *assemblyPlan) {
    NSString *eventName = options->eventName;
    NSString *grid = options->grid;
    NSString *buildMode = options->buildMode;
    NSString *projectName = options->projectName;
    NSInteger segmentMinStep = options->segmentMinStep;
    NSInteger segmentMaxStep = options->segmentMaxStep;
    long long randomSeed = options->randomSeed;
    BOOL allowClipReuse = options->allowClipReuse;
    BOOL includeAudio = options->includeAudio;
    BOOL targetCurrentTimeline = options->targetCurrentTimeline;
    BOOL dryRun = options->dryRun;
    id timeline = candidates->timeline;
    id sequence = candidates->sequence;
    SpliceKit_CMTime frameDuration = candidates->frameDuration;
    NSArray<NSDictionary *> *activeVisibleEntries = candidates->activeVisibleEntries;
    NSDictionary *sourceEntry = candidates->sourceEntry;
    id sourceItem = candidates->sourceItem;
    SpliceKit_CMTimeRange sourceClipRange = candidates->sourceClipRange;
    double tempo = candidates->tempo;
    double sourceDuration = candidates->sourceDuration;
    NSString *sourceMediaURL = candidates->sourceMediaURL;
    id sourceInsertObject = candidates->sourceInsertObject;
    NSArray *events = candidates->events;
    NSArray<NSMutableDictionary *> *clipPool = candidates->clipPool;
    SpliceKit_BrowserClipLookup *browserLookup = &candidates->browserLookup;
    NSMutableArray<NSMutableDictionary *> *plan = assemblyPlan->entries;
    NSUInteger assignedClipCount = assemblyPlan->assignedClipCount;
    NSUInteger gapCount = assemblyPlan->gapCount;

    NSString *destinationProjectName = targetCurrentTimeline
        ? (SpliceKit_displayNameForItem(sequence).length > 0 ? SpliceKit_displayNameForItem(sequence) : projectName)
        : projectName;

    if (dryRun) {
        return @{
            @"status": @"ok",
            @"dryRun": @YES,
            @"buildMethod": buildMode,
            @"grid": grid,
            @"projectName": destinationProjectName,
            @"randomSeed": @(randomSeed),
            @"segmentMinStep": @(segmentMinStep),
            @"segmentMaxStep": @(segmentMaxStep),
            @"allowClipReuse": @(allowClipReuse),
            @"targetCurrentTimeline": @(targetCurrentTimeline),
            @"source": @{
                @"handle": SpliceKit_storeHandle(sourceItem),
                @"name": sourceEntry[@"name"] ?: @"",
                @"tempo": @(tempo),
                @"duration": @(sourceDuration),
            },
            @"segmentCount": @(plan.count),
            @"assignedClipCount": @(assignedClipCount),
            @"gapCount": @(gapCount),
            @"clipPoolCount": @(clipPool.count),
            @"plan": plan,
        };
    }

    double frameSeconds = SpliceKit_secondsFromTime(frameDuration);
    if (!isfinite(frameSeconds) || frameSeconds <= 0.000001) {
        frameSeconds = 1.0 / 24.0;
    }

    // Quantize each segment's offset from its ORIGINAL beat boundary time
    // to prevent cumulative rounding drift across hundreds of segments.
    long long totalDurationFrames = 0;
    for (NSMutableDictionary *entry in plan) {
        double startSeconds = [entry[@"timelineStartSeconds"] doubleValue];
        double endSeconds = startSeconds + [entry[@"durationSeconds"] doubleValue];
        long long startFrames = MAX(0LL, llround(startSeconds / frameSeconds));
        long long endFrames = MAX(startFrames + 1, llround(endSeconds / frameSeconds));
        long long durationFrames = endFrames - startFrames;

        entry[@"timelineOffsetFrames"] = @(startFrames);
        entry[@"durationFrames"] = @(durationFrames);
        totalDurationFrames = endFrames;

        NSNumber *inSecondsValue = entry[@"inSeconds"];
        if (inSecondsValue) {
            long long inFrames = MAX(0LL, llround([inSecondsValue doubleValue] / frameSeconds));
            entry[@"inFrames"] = @(inFrames);
        }
    }

    id targetEvent = nil;
    NSString *targetEventName = @"";
    if (!targetCurrentTimeline) {
        targetEvent = SpliceKit_findAssemblyEvent((NSArray *)events, eventName);
        if (!targetEvent) {
            return @{@"error": @"Couldn't find a target event for project creation"};
        }
        targetEventName = SpliceKit_displayNameForItem(targetEvent) ?: @"SpliceKit Tests";
    }
    NSString *songMediaURLForBuild = sourceMediaURL.length > 0
        ? sourceMediaURL
        : SpliceKit_assemblyMediaURLForClip(browserLookup, sourceInsertObject, NULL);

    if ([buildMode isEqualToString:@"fcpxml"]) {
        NSString *fcpxmlError = nil;
        NSString *xml = SpliceKit_buildRandomClipAssemblyFCPXML(
            plan,
            destinationProjectName,
            targetEventName,
            frameDuration,
            includeAudio ? songMediaURLForBuild : @"",
            totalDurationFrames,
            &fcpxmlError);
        if (xml.length == 0) {
            return @{@"error": fcpxmlError ?: @"Failed to build the song-cut FCPXML document"};
        }

        NSDictionary *importResult = SpliceKit_handleFCPXMLImport(@{
            @"xml": xml,
            @"internal": @YES,
        }) ?: @{};
        if ([importResult[@"error"] isKindOfClass:[NSString class]]) {
            return @{@"error": importResult[@"error"]};
        }

        return @{
            @"status": @"ok",
            @"dryRun": @NO,
            @"grid": grid,
            @"projectName": destinationProjectName,
            @"randomSeed": @(randomSeed),
            @"segmentMinStep": @(segmentMinStep),
            @"segmentMaxStep": @(segmentMaxStep),
            @"allowClipReuse": @(allowClipReuse),
            @"targetCurrentTimeline": @NO,
            @"source": @{
                @"handle": SpliceKit_storeHandle(sourceItem),
                @"name": sourceEntry[@"name"] ?: @"",
                @"tempo": @(tempo),
                @"duration": @(sourceDuration),
            },
            @"segmentCount": @(plan.count),
            @"assignedClipCount": @(assignedClipCount),
            @"appliedClipCount": @(assignedClipCount),
            @"failedSegmentCount": @0,
            @"omittedSegmentCount": @0,
            @"gapCount": @0,
            @"clipPoolCount": @(clipPool.count),
            @"buildMethod": @"fcpxml",
            @"projectFound": @YES,
            @"projectLoaded": @NO,
            @"fcpxmlImport": importResult,
            @"songAudioInserted": @(includeAudio && songMediaURLForBuild.length > 0),
            @"songAudioError": (includeAudio && songMediaURLForBuild.length == 0)
                ? @"The selected song could not be resolved to a media URL for the FCPXML build"
                : @"",
            @"projectHandle": @"",
            @"plan": plan,
        };
    }

    NSDictionary *nativeProject = targetCurrentTimeline
        ? @{
            @"ok": @YES,
            @"loaded": @YES,
            @"sequence": sequence,
            @"sequenceHandle": SpliceKit_storeHandle(sequence) ?: @"",
            @"createdObjectClass": @"",
            @"eventName": @"",
            @"reusedCurrentTimeline": @YES,
        }
        : (SpliceKit_createNativeProjectSequence(destinationProjectName, targetEvent) ?: @{});
    NSMutableDictionary *nativeProjectResult = [nativeProject mutableCopy];
    [nativeProjectResult removeObjectForKey:@"sequence"];
    id importedSequence = nativeProject[@"sequence"];
    BOOL loadedSequence = [nativeProject[@"loaded"] boolValue];
    __block id buildTimeline = targetCurrentTimeline ? timeline : nil;

    if (targetCurrentTimeline) {
        if (activeVisibleEntries.count > 0) {
            return @{@"error": @"targetCurrentTimeline requires the active timeline to be empty before assembly"};
        }
    } else if (loadedSequence) {
        SpliceKit_spinUntil(4.0, ^BOOL{
            id candidate = SpliceKit_getActiveTimelineModule();
            id activeSequence = [candidate respondsToSelector:@selector(sequence)]
                ? ((id (*)(id, SEL))objc_msgSend)(candidate, @selector(sequence))
                : nil;
            NSString *activeName = [activeSequence respondsToSelector:@selector(displayName)]
                ? ((id (*)(id, SEL))objc_msgSend)(activeSequence, @selector(displayName))
                : nil;
            if (activeSequence && (activeSequence == importedSequence ||
                                   [activeName isEqualToString:destinationProjectName])) {
                buildTimeline = candidate;
                return YES;
            }
            return NO;
        });
    }

    NSUInteger appliedSegments = 0;
    NSUInteger failedSegments = 0;
    long long builtDurationFrames = 0;
    NSMutableDictionary *nativeErrors = [NSMutableDictionary dictionary];

    if (loadedSequence && buildTimeline) {
        NSMutableArray *segmentRanges = [NSMutableArray arrayWithCapacity:plan.count];
        NSMutableArray<NSMutableDictionary *> *segmentEntries = [NSMutableArray arrayWithCapacity:plan.count];
        for (NSMutableDictionary *entry in plan) {
            id sourceClip = SpliceKit_normalizeSourceObjectForInsertion(
                SpliceKit_resolveHandle(entry[@"clipHandle"]), browserLookup);
            if (!sourceClip) {
                entry[@"status"] = @"failed";
                entry[@"reason"] = @"Source clip handle could not be resolved";
                failedSegments++;
                continue;
            }

            SpliceKit_CMTimeRange sourceClipRange = SpliceKit_clipRangeForItem(sourceClip);
            int32_t segmentTimescale = sourceClipRange.start.timescale > 0
                ? sourceClipRange.start.timescale
                : (sourceClipRange.duration.timescale > 0
                    ? sourceClipRange.duration.timescale
                    : (frameDuration.timescale > 0 ? frameDuration.timescale : 6000));
            double inSeconds = [entry[@"inFrames"] longLongValue] * frameSeconds;
            double durationSeconds = [entry[@"durationFrames"] longLongValue] * frameSeconds;
            SpliceKit_CMTimeRange segmentRange = sourceClipRange;
            segmentRange.start = SpliceKit_addSecondsToCMTime(sourceClipRange.start, inSeconds);
            segmentRange.duration = SpliceKit_makeCMTimeWithTimescale(durationSeconds, segmentTimescale);

            id mediaRange = SpliceKit_mediaRangeObject(sourceClip, segmentRange);
            if (!mediaRange) {
                entry[@"status"] = @"failed";
                entry[@"reason"] = @"Failed to build the source media range";
                failedSegments++;
                continue;
            }
            [segmentRanges addObject:mediaRange];
            [segmentEntries addObject:entry];
            builtDurationFrames += [entry[@"durationFrames"] longLongValue];
        }

        NSString *appendError = segmentRanges.count == 0 ? @"No source clip could be resolved"
            : SpliceKit_placeMediaRanges(buildTimeline, segmentRanges, SpliceKit_MediaPlacementAppend, @"all");
        if (appendError) {
            return @{@"error": [NSString stringWithFormat:@"Could not add the segments to \"%@\": %@",
                                  destinationProjectName, appendError]};
        }
        for (NSMutableDictionary *entry in segmentEntries) entry[@"status"] = @"applied";
        appliedSegments = segmentEntries.count;
    } else {
        nativeErrors[@"project"] = [nativeProject[@"error"] isKindOfClass:[NSString class]]
            ? nativeProject[@"error"] : @"Failed to create or load the native target project";
    }

    BOOL songAudioInserted = NO;
    NSString *songAudioError = @"";
    if (loadedSequence && buildTimeline && includeAudio && sourceInsertObject && builtDurationFrames > 0) {
        double targetSongSeconds = MIN(sourceDuration, builtDurationFrames * frameSeconds);
        int32_t songTimescale = sourceClipRange.duration.timescale > 0
            ? sourceClipRange.duration.timescale
            : (frameDuration.timescale > 0 ? frameDuration.timescale : 6000);
        SpliceKit_CMTimeRange songInsertRange = sourceClipRange;
        songInsertRange.duration = SpliceKit_makeCMTimeWithTimescale(targetSongSeconds, songTimescale);

        // Appending leaves the playhead at the end; the song connects at the start.
        id songRange = SpliceKit_mediaRangeObject(
            SpliceKit_normalizeSourceObjectForInsertion(sourceInsertObject, browserLookup), songInsertRange);
        CMTime zero = CMTimeMake(0, frameDuration.timescale);
        if (!songRange) {
            songAudioError = @"Could not prepare the source song for insertion";
        } else if (!SpliceKit_setEditPlayhead(buildTimeline, zero) ||
                   !SpliceKit_waitForEditPlayhead(buildTimeline, zero, 0.75)) {
            songAudioError = @"Could not move the playhead to the start for the song";
        } else {
            songAudioError = SpliceKit_placeMediaRanges(
                buildTimeline, @[songRange], SpliceKit_MediaPlacementConnect, @"audio") ?: @"";
            songAudioInserted = songAudioError.length == 0;
            SpliceKit_setEditPlayhead(buildTimeline, zero);
        }
    } else if (includeAudio && !sourceInsertObject) {
        songAudioError = @"Couldn't resolve the selected beat source song for native insertion";
    } else if (includeAudio && builtDurationFrames <= 0) {
        songAudioError = @"No video segments were appended, so the song was not connected";
    }

    return @{
        @"status": @"ok",
        @"dryRun": @NO,
        @"grid": grid,
        @"projectName": destinationProjectName,
        @"randomSeed": @(randomSeed),
        @"segmentMinStep": @(segmentMinStep),
        @"segmentMaxStep": @(segmentMaxStep),
        @"allowClipReuse": @(allowClipReuse),
        @"targetCurrentTimeline": @(targetCurrentTimeline),
        @"source": @{
            @"handle": SpliceKit_storeHandle(sourceItem),
            @"name": sourceEntry[@"name"] ?: @"",
            @"tempo": @(tempo),
            @"duration": @(sourceDuration),
        },
        @"segmentCount": @(plan.count),
        @"assignedClipCount": @(assignedClipCount),
        @"appliedClipCount": @(appliedSegments),
        @"failedSegmentCount": @(failedSegments),
        @"omittedSegmentCount": @0,
        @"gapCount": @0,
        @"clipPoolCount": @(clipPool.count),
        @"buildMethod": buildMode,
        @"projectFound": @(importedSequence != nil),
        @"projectLoaded": @(loadedSequence && buildTimeline != nil),
        @"nativeProject": nativeProjectResult ?: @{},
        @"nativeErrors": nativeErrors,
        @"songAudioInserted": @(songAudioInserted),
        @"songAudioError": songAudioError ?: @"",
        @"projectHandle": importedSequence ? SpliceKit_storeHandle(importedSequence) : @"",
        @"plan": plan,
    };
}
