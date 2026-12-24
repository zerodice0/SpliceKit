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

static BOOL SpliceKit_waitForAssemblyUI(BOOL (^check)(void)) {
    NSTimeInterval deadline = NSProcessInfo.processInfo.systemUptime + 4;
    do {
        __block BOOL ready = NO;
        SpliceKit_executeOnMainThread(^{ ready = check(); });
        if (ready) return YES;
        [NSThread sleepForTimeInterval:0.05];
    } while (NSProcessInfo.processInfo.systemUptime < deadline);
    return NO;
}

static NSDictionary *SpliceKit_createNativeProjectSequence(NSString *projectName, id library, id targetEvent) {
    __block NSDictionary *creation = nil;
    __block id previousSequence = nil;
    SpliceKit_executeOnMainThread(^{
        if (![SpliceKit_activeLibraries() containsObject:library]) {
            creation = @{@"error": @"The target library closed before project creation"};
            return;
        }
        NSArray *events = ((id (*)(id, SEL))objc_msgSend)(library, @selector(events));
        if (![events containsObject:targetEvent]) {
            creation = @{@"error": @"The target event is no longer in the library"};
            return;
        }
        NSString *busy = SpliceKit_openEditError(targetEvent);
        if (busy) { creation = @{@"error": busy}; return; }
        previousSequence = SpliceKit_projectSequence(SpliceKit_findSequenceNamedInActiveLibraries(projectName));
        SEL libraryItemSel = @selector(libraryItem);
        id eventItem = [targetEvent respondsToSelector:libraryItemSel]
            ? ((id (*)(id, SEL))objc_msgSend)(targetEvent, libraryItemSel) : targetEvent;
        Class projectDoc = objc_getClass("FFProjectDocument");
        SEL create = @selector(actionNewProject:name:sequence:actionName:error:);
        if (!eventItem || ![projectDoc respondsToSelector:create]) {
            creation = @{@"error": @"Final Cut Pro cannot create a project in the target event"};
            return;
        }
        NSError *error = nil;
        id project = ((id (*)(id, SEL, id, id, id, id, NSError **))objc_msgSend)(
            projectDoc, create, eventItem, projectName, nil, @"SpliceKit Song Cut", &error);
        creation = project ? @{@"project": project, @"eventName": SpliceKit_displayNameForItem(targetEvent)}
                           : @{@"error": error.localizedDescription ?: @"Native project creation returned nil"};
    });
    id project = creation[@"project"];
    if (!project) return @{@"ok": @NO, @"error": creation[@"error"] ?: @"Could not create the native project"};
    __block NSMutableDictionary *diag = [@{@"ok": @NO,
        @"createdObjectClass": NSStringFromClass([project class]), @"eventName": creation[@"eventName"]} mutableCopy];
    SpliceKit_waitForAssemblyUI(^BOOL{
        id sequence = SpliceKit_projectSequence(project);
        if (sequence == project || ![sequence isKindOfClass:objc_getClass("FFAnchoredSequence")]) {
            sequence = SpliceKit_projectSequence(SpliceKit_findSequenceNamedInActiveLibraries(projectName));
            if (sequence == previousSequence || ![SpliceKit_displayNameForItem(sequence) isEqualToString:projectName] ||
                ![sequence respondsToSelector:@selector(library)] ||
                ((id (*)(id, SEL))objc_msgSend)(sequence, @selector(library)) != library) return NO;
        }
        BOOL loaded = SpliceKit_loadSequenceInActiveEditor(sequence);
        diag[@"sequence"] = sequence;
        diag[@"sequenceHandle"] = SpliceKit_storeHandle(sequence) ?: @"";
        diag[@"loaded"] = @(loaded);
        diag[@"ok"] = @(loaded);
        if (!loaded) diag[@"error"] = @"Created project but failed to load it into the active editor";
        return YES;
    });
    if (!diag[@"sequence"]) diag[@"error"] = @"Created the native project clip, but could not resolve the backing sequence";
    return diag;
}

static BOOL SpliceKit_assemblyTimelineIsActive(id timeline, id sequence) {
    if (timeline != SpliceKit_getActiveTimelineModule()) return NO;
    id current = ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence));
    if (current != sequence && SpliceKit_projectSequence(current) != sequence) return NO;
    if (![timeline respondsToSelector:@selector(rootItem)]) return YES;
    id root = ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(rootItem));
    id spine = ((id (*)(id, SEL))objc_msgSend)(sequence, @selector(primaryObject));
    return root == spine;
}

static NSDictionary *SpliceKit_placeAssemblyMedia(id buildTimeline, id importedSequence,
    BOOL targetCurrentTimeline, BOOL includeAudio, id sourceInsertObject, SpliceKit_CMTimeRange sourceClipRange,
    double sourceDuration, SpliceKit_CMTime frameDuration, double frameSeconds, NSString *destinationProjectName,
    NSArray<NSMutableDictionary *> *plan, NSDictionary *nativeProject);

NSDictionary *SpliceKit_buildAssembly(const SpliceKit_AssemblyOptions *options,
    SpliceKit_AssemblyCandidates *candidates, const SpliceKit_AssemblyPlan *assemblyPlan) {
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
    NSDictionary *sourceEntry = candidates->sourceEntry;
    id sourceItem = candidates->sourceItem;
    SpliceKit_CMTimeRange sourceClipRange = candidates->sourceClipRange;
    double tempo = candidates->tempo;
    double sourceDuration = candidates->sourceDuration;
    NSString *sourceMediaURL = candidates->sourceMediaURL;
    id sourceInsertObject = candidates->sourceInsertObject;
    NSArray<NSMutableDictionary *> *clipPool = candidates->clipPool;
    NSMutableArray<NSMutableDictionary *> *plan = assemblyPlan->entries;
    NSUInteger assignedClipCount = assemblyPlan->assignedClipCount;
    NSUInteger gapCount = assemblyPlan->gapCount;

    NSString *destinationProjectName = targetCurrentTimeline && candidates->sequenceName.length
        ? candidates->sequenceName : projectName;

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

    NSString *songMediaURLForBuild = sourceMediaURL;
    if ([buildMode isEqualToString:@"fcpxml"]) {
        if (includeAudio && !songMediaURLForBuild.length) {
            return @{@"error": @"The selected song does not expose a media URL, so it cannot be attached in the FCPXML build"};
        }
        NSString *fcpxmlError = nil;
        NSString *xml = SpliceKit_buildRandomClipAssemblyFCPXML(
            plan,
            destinationProjectName,
            candidates->targetEventName,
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
        if (![importResult[@"status"] isEqualToString:@"ok"] ||
            (importResult[@"importOK"] && ![importResult[@"importOK"] boolValue])) {
            return @{@"error": @"Final Cut Pro did not import the assembly FCPXML"};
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
        : SpliceKit_createNativeProjectSequence(destinationProjectName, candidates->library, candidates->targetEvent);
    NSMutableDictionary *nativeProjectResult = [nativeProject mutableCopy];
    [nativeProjectResult removeObjectForKey:@"sequence"];
    id importedSequence = nativeProject[@"sequence"];
    BOOL loadedSequence = [nativeProject[@"loaded"] boolValue];
    __block id buildTimeline = targetCurrentTimeline ? timeline : nil;

    if (!targetCurrentTimeline && loadedSequence) {
        SpliceKit_waitForAssemblyUI(^BOOL{
            id candidate = SpliceKit_getActiveTimelineModule();
            id activeSequence = [candidate respondsToSelector:@selector(sequence)]
                ? ((id (*)(id, SEL))objc_msgSend)(candidate, @selector(sequence)) : nil;
            if (activeSequence != importedSequence && SpliceKit_projectSequence(activeSequence) != importedSequence) return NO;
            buildTimeline = candidate;
            return YES;
        });
    }

    __block NSDictionary *result = @{@"error": @"Final Cut Pro could not start timeline placement"};
    SpliceKit_executeOnMainThread(^{
        result = SpliceKit_placeAssemblyMedia(buildTimeline, importedSequence, targetCurrentTimeline,
            includeAudio, sourceInsertObject, sourceClipRange, sourceDuration, frameDuration,
            frameSeconds, destinationProjectName, plan, nativeProject);
    });
    if (result[@"error"]) return result;
    NSUInteger appliedSegments = [result[@"applied"] unsignedIntegerValue];
    NSUInteger failedSegments = [result[@"failed"] unsignedIntegerValue];
    BOOL songAudioInserted = [result[@"songInserted"] boolValue];
    NSString *songAudioError = result[@"songError"];
    NSDictionary *nativeErrors = result[@"nativeErrors"];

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

static NSDictionary *SpliceKit_placeAssemblyMedia(id buildTimeline, id importedSequence,
    BOOL targetCurrentTimeline, BOOL includeAudio, id sourceInsertObject, SpliceKit_CMTimeRange sourceClipRange,
    double sourceDuration, SpliceKit_CMTime frameDuration, double frameSeconds, NSString *destinationProjectName,
    NSArray<NSMutableDictionary *> *plan, NSDictionary *nativeProject) {
    if (buildTimeline) {
        if (!SpliceKit_assemblyTimelineIsActive(buildTimeline, importedSequence)) {
            return @{@"error": @"The active project changed before beat assembly"};
        }
        NSString *busy = SpliceKit_openEditError(importedSequence);
        if (busy) return @{@"error": busy};
        if (targetCurrentTimeline) {
            id spine = ((id (*)(id, SEL))objc_msgSend)(importedSequence, @selector(primaryObject));
            NSArray *items = SpliceKit_mixerArrayFromContainer(
                ((id (*)(id, SEL))objc_msgSend)(spine, @selector(containedItems)));
            NSMutableArray *visible = [NSMutableArray array];
            NSMutableSet *visited = [NSMutableSet set];
            for (id item in items) {
                SpliceKit_collectVisibleTimelineEntries(item, spine, visible, visited);
                if (visible.count > 0) {
                    return @{@"error": @"targetCurrentTimeline requires the active timeline to be empty before assembly"};
                }
            }
        }
    }
    NSUInteger appliedSegments = 0;
    NSUInteger failedSegments = 0;
    long long builtDurationFrames = 0;
    NSMutableDictionary *nativeErrors = [NSMutableDictionary dictionary];

    if (buildTimeline) {
        NSMutableArray *segmentRanges = [NSMutableArray arrayWithCapacity:plan.count];
        NSMutableArray<NSMutableDictionary *> *segmentEntries = [NSMutableArray arrayWithCapacity:plan.count];
        for (NSMutableDictionary *entry in plan) {
            id sourceClip = SpliceKit_resolveHandle(entry[@"clipHandle"]);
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
    if (buildTimeline && includeAudio && sourceInsertObject && builtDurationFrames > 0) {
        double targetSongSeconds = MIN(sourceDuration, builtDurationFrames * frameSeconds);
        int32_t songTimescale = sourceClipRange.duration.timescale > 0
            ? sourceClipRange.duration.timescale
            : (frameDuration.timescale > 0 ? frameDuration.timescale : 6000);
        SpliceKit_CMTimeRange songInsertRange = sourceClipRange;
        songInsertRange.duration = SpliceKit_makeCMTimeWithTimescale(targetSongSeconds, songTimescale);

        // Appending leaves the playhead at the end; the song connects at the start.
        id songRange = SpliceKit_mediaRangeObject(sourceInsertObject, songInsertRange);
        CMTime zero = CMTimeMake(0, frameDuration.timescale);
        if (!SpliceKit_assemblyTimelineIsActive(buildTimeline, importedSequence)) {
            songAudioError = @"The active project changed before the song could be connected";
        } else if (!songRange) {
            songAudioError = @"Could not prepare the source song for insertion";
        } else if (!SpliceKit_setEditPlayhead(buildTimeline, zero) ||
                   !SpliceKit_waitForEditPlayhead(buildTimeline, zero, 0.75) ||
                   !SpliceKit_assemblyTimelineIsActive(buildTimeline, importedSequence)) {
            songAudioError = @"Could not move the playhead to the start for the song";
        } else {
            songAudioError = SpliceKit_openEditError(importedSequence) ?: SpliceKit_placeMediaRanges(
                buildTimeline, @[songRange], SpliceKit_MediaPlacementConnect, @"audio") ?: @"";
            songAudioInserted = songAudioError.length == 0;
            if (SpliceKit_assemblyTimelineIsActive(buildTimeline, importedSequence)) {
                SpliceKit_setEditPlayhead(buildTimeline, zero);
            }
        }
    } else if (includeAudio && !sourceInsertObject) {
        songAudioError = @"Couldn't resolve the selected beat source song for native insertion";
    } else if (includeAudio && builtDurationFrames <= 0) {
        songAudioError = @"No video segments were appended, so the song was not connected";
    }

    return @{@"applied": @(appliedSegments), @"failed": @(failedSegments), @"nativeErrors": nativeErrors,
             @"songInserted": @(songAudioInserted), @"songError": songAudioError};
}
