//
//  SpliceKitAssemblyCandidates.m
//  Collects beat sources and eligible video clips for random assembly.
//

#import "SpliceKitAssemblyInternal.h"

NSDictionary *SpliceKit_snapshotAssemblyCandidates(const SpliceKit_AssemblyOptions *options,
    SpliceKit_AssemblyCandidates *candidates) {
    NSString *sourceHandle = options->sourceHandle;
    NSString *sourceProjectName = options->sourceProjectName;
    NSString *clipSourceProjectName = options->clipSourceProjectName;
    NSArray *clipHandles = options->clipHandles;
    NSString *eventName = options->eventName;
    NSString *grid = options->grid;

    id timeline = SpliceKit_getActiveTimelineModule();
    if (!timeline) { return @{@"error": @"No active timeline module"}; }

    id sequence = [timeline respondsToSelector:@selector(sequence)]
        ? ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence)) : nil;
    if (!sequence) { return @{@"error": @"No sequence in timeline"}; }

    id primaryObj = [sequence respondsToSelector:@selector(primaryObject)]
        ? ((id (*)(id, SEL))objc_msgSend)(sequence, @selector(primaryObject)) : nil;
    if (!primaryObj) { return @{@"error": @"Cannot access primary storyline"}; }

    SpliceKit_CMTime frameDuration = {100, 2400, 1, 0};
    SEL frameDurationSel = NSSelectorFromString(@"frameDuration");
    if ([sequence respondsToSelector:frameDurationSel]) {
        SpliceKit_CMTime fd = ((SpliceKit_CMTime (*)(id, SEL))STRET_MSG)(sequence, frameDurationSel);
        if (fd.value > 0 && fd.timescale > 0) frameDuration = fd;
    }

    NSArray *rootItems = SpliceKit_mixerArrayFromContainer(
        ((id (*)(id, SEL))objc_msgSend)(primaryObj, @selector(containedItems))) ?: @[];

    NSMutableArray<NSDictionary *> *activeVisibleEntries = [NSMutableArray array];
    NSMutableSet<NSString *> *visited = [NSMutableSet set];
    for (id item in rootItems) {
        SpliceKit_collectVisibleTimelineEntries(item, primaryObj, activeVisibleEntries, visited);
    }

    NSArray *selectedItems = nil;
    NSMutableSet<NSString *> *selectedKeys = [NSMutableSet set];
    SEL selectedSel = NSSelectorFromString(@"selectedItems:includeItemBeforePlayheadIfLast:");
    if ([timeline respondsToSelector:selectedSel]) {
        id selItems = ((id (*)(id, SEL, BOOL, BOOL))objc_msgSend)(timeline, selectedSel, NO, NO);
        selectedItems = SpliceKit_mixerArrayFromContainer(selItems);
    } else if ([timeline respondsToSelector:@selector(selectedItems)]) {
        selectedItems = SpliceKit_mixerArrayFromContainer(
            ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(selectedItems)));
    }
    for (id selectedItem in selectedItems) {
        NSString *pointerKey = SpliceKit_handlePointerKey(selectedItem);
        if (pointerKey.length > 0) [selectedKeys addObject:pointerKey];
    }

    NSDictionary *sourceContext = nil;
    NSArray<NSDictionary *> *sourceVisibleEntries = nil;
    id sourcePrimaryObj = nil;
    if (sourceProjectName.length > 0) {
        sourceContext = SpliceKit_findVisibleEntryContextNamed(sourceProjectName);
        if ([sourceContext[@"error"] isKindOfClass:[NSString class]]) {
            return @{@"error": sourceContext[@"error"]};
        }
        sourceVisibleEntries = sourceContext[@"visibleEntries"];
        sourcePrimaryObj = sourceContext[@"primaryObject"];
        if (sourceVisibleEntries.count == 0) {
            return @{@"error": [NSString stringWithFormat:@"No visible clips found in sourceProjectName \"%@\"", sourceProjectName]};
        }
    } else {
        sourceVisibleEntries = activeVisibleEntries;
        sourcePrimaryObj = primaryObj;
    }

    NSDictionary *sourceEntry = nil;
    NSString *sourceKey = nil;
    if (sourceHandle.length > 0) {
        id sourceObj = SpliceKit_resolveHandle(sourceHandle);
        if (!sourceObj) {
            return @{@"error": [NSString stringWithFormat:@"Source handle not found: %@", sourceHandle]};
        }
        sourceKey = SpliceKit_handlePointerKey(sourceObj);
        for (NSDictionary *entry in sourceVisibleEntries) {
            if ([entry[@"pointerKey"] isEqualToString:sourceKey]) {
                sourceEntry = entry;
                break;
            }
        }
        if (!sourceEntry) {
            return @{@"error": sourceProjectName.length > 0
                ? @"Source clip handle is not visible in the requested source project"
                : @"Source clip is not visible in the active timeline"};
        }
    } else {
        NSArray *orderedEntries = [sourceVisibleEntries sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *lhs, NSDictionary *rhs) {
            return [lhs[@"start"] compare:rhs[@"start"]];
        }];
        if (sourceProjectName.length == 0) {
            for (NSDictionary *entry in orderedEntries) {
                if (![selectedKeys containsObject:entry[@"pointerKey"]]) continue;
                if (![entry[@"hasTimingMetadata"] boolValue] || ![entry[@"hasAudio"] boolValue]) continue;
                sourceEntry = entry;
                break;
            }
        }
        if (!sourceEntry) {
            for (NSDictionary *entry in orderedEntries) {
                if (![entry[@"hasTimingMetadata"] boolValue] || ![entry[@"hasAudio"] boolValue]) continue;
                if (![entry[@"beatGridEnabled"] boolValue]) continue;
                sourceEntry = entry;
                break;
            }
        }
        if (!sourceEntry) {
            for (NSDictionary *entry in orderedEntries) {
                if ([entry[@"hasTimingMetadata"] boolValue] && [entry[@"hasAudio"] boolValue]) {
                    sourceEntry = entry;
                    break;
                }
            }
        }
        if (!sourceEntry) {
            return @{@"error": sourceProjectName.length > 0
                ? [NSString stringWithFormat:@"No beat-detected audio clip found in sourceProjectName \"%@\"", sourceProjectName]
                : @"No beat-detected audio clip found in the active timeline. Select one or pass sourceHandle."};
        }
        sourceKey = sourceEntry[@"pointerKey"];
    }

    id sourceItem = sourceEntry[@"item"];
    if (!SpliceKit_boolForSelector(sourceItem, @"hasTimingMetadata")) {
        return @{@"error": @"Source clip does not have Apple timing metadata. Run beat detection on it first."};
    }
    SpliceKit_CMTimeRange sourceClipRange = SpliceKit_clipRangeForItem(sourceItem);

    double sourceStartSec = 0.0;
    double sourceEndSec = 0.0;
    double tempo = 0.0;
    NSArray<NSNumber *> *timelineGrid = SpliceKit_translateTimingMetadataToTimeline(
        sourceItem, sourcePrimaryObj, grid, &sourceStartSec, &sourceEndSec, &tempo);
    double sourceDuration = sourceEndSec - sourceStartSec;
    if (timelineGrid.count == 0 || sourceDuration <= 0.0001) {
        return @{@"error": @"Source clip has no usable timing metadata for the requested grid"};
    }
    NSMutableArray<NSNumber *> *boundaries = [NSMutableArray arrayWithObject:@0.0];
    for (NSNumber *markerNum in timelineGrid) {
        double relative = [markerNum doubleValue] - sourceStartSec;
        if (relative > 0.0001 && relative < sourceDuration - 0.0001) {
            [boundaries addObject:@(relative)];
        }
    }
    [boundaries addObject:@(sourceDuration)];
    NSArray<NSNumber *> *sortedBoundaries = SpliceKit_sortedUniqueSeconds(boundaries, 0.0001);
    if (sortedBoundaries.count < 2) {
        return @{@"error": @"Not enough beat boundaries found inside the source clip"};
    }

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

    id targetEvent = nil;
    NSString *targetEventName = @"";
    if (!options->targetCurrentTimeline && !options->dryRun) {
        for (id event in (NSArray *)events) {
            NSString *name = SpliceKit_displayNameForItem(event);
            if (!eventName.length || [name localizedCaseInsensitiveContainsString:eventName]) {
                targetEvent = event;
                targetEventName = name;
                break;
            }
        }
        if (!targetEvent) return @{@"error": @"Couldn't find a target event for project creation"};
    }

    if ((options->includeAudio && !options->dryRun) || clipSourceProjectName.length > 0) {
        NSMutableArray *browserClips = [NSMutableArray array];
        for (id openLibrary in (NSArray *)libs) {
            if (![openLibrary respondsToSelector:eventsSel]) continue;
            NSArray *openEvents = ((id (*)(id, SEL))objc_msgSend)(openLibrary, eventsSel);
            for (id event in openEvents) {
                for (id clip in SpliceKit_copyBrowserClipsForEvent(event)) {
                    [browserClips addObject:@{@"clip": clip, @"name": SpliceKit_displayNameForItem(clip)}];
                }
            }
        }
        candidates->browserLookup.clips = browserClips;
    }

    NSMutableSet<NSString *> *requestedClipKeys = [NSMutableSet set];
    for (id handleValue in clipHandles) {
        if (![handleValue isKindOfClass:[NSString class]]) continue;
        id clipObj = SpliceKit_resolveHandle(handleValue);
        NSString *pointerKey = SpliceKit_handlePointerKey(clipObj);
        if (pointerKey.length > 0) [requestedClipKeys addObject:pointerKey];
    }

    NSMutableArray<NSMutableDictionary *> *clipPool = [NSMutableArray array];
    if (clipSourceProjectName.length > 0) {
        NSDictionary *clipSourceContext = SpliceKit_findVisibleEntryContextNamed(clipSourceProjectName);
        if ([clipSourceContext[@"error"] isKindOfClass:[NSString class]]) {
            return @{@"error": clipSourceContext[@"error"]};
        }

        NSArray<NSDictionary *> *clipEntries = clipSourceContext[@"visibleEntries"];
        if (clipEntries.count == 0) {
            return @{@"error": [NSString stringWithFormat:@"No visible clips found in clipSourceProjectName \"%@\"", clipSourceProjectName]};
        }

        for (NSDictionary *entry in clipEntries) {
            id clip = entry[@"item"];
            NSString *pointerKey = entry[@"pointerKey"];
            if (pointerKey.length == 0) continue;
            if (requestedClipKeys.count > 0 && ![requestedClipKeys containsObject:pointerKey]) continue;
            if (![entry[@"hasVideo"] boolValue] || [entry[@"isAudioOnly"] boolValue]) continue;

            double durationSec = [entry[@"end"] doubleValue] - [entry[@"start"] doubleValue];
            if (durationSec <= 0.050) continue;

            [clipPool addObject:[@{
                @"clip": clip,
                @"pointerKey": pointerKey,
                @"name": entry[@"name"] ?: @"Clip",
                @"event": clipSourceProjectName,
                @"durationSeconds": @(durationSec),
            } mutableCopy]];
        }
    } else {
        for (id event in (NSArray *)events) {
            NSString *browserEventName = SpliceKit_displayNameForItem(event);
            if (eventName.length > 0 &&
                ![[browserEventName lowercaseString] containsString:[eventName lowercaseString]]) {
                continue;
            }

            NSArray *clips = SpliceKit_copyBrowserClipsForEvent(event);
            for (id clip in clips) {
                NSString *pointerKey = SpliceKit_handlePointerKey(clip);
                if (pointerKey.length == 0) continue;
                if (requestedClipKeys.count > 0 && ![requestedClipKeys containsObject:pointerKey]) continue;

                BOOL hasVideo = SpliceKit_boolForSelector(clip, @"hasVideo");
                BOOL hasContainedItems = SpliceKit_boolForSelector(clip, @"hasContainedItems");
                if (!hasVideo) {
                    NSString *className = NSStringFromClass([clip class]);
                    hasVideo = [className containsString:@"Video"] ||
                               [className containsString:@"Media"] ||
                               [className containsString:@"Asset"] ||
                               [className containsString:@"Clip"] ||
                               [className containsString:@"Sequence"] ||
                               hasContainedItems;
                }
                if (!hasVideo) continue;

                double durationSec = 0.0;
                if ([clip respondsToSelector:@selector(duration)]) {
                    SpliceKit_CMTime duration = ((SpliceKit_CMTime (*)(id, SEL))STRET_MSG)(clip, @selector(duration));
                    durationSec = SpliceKit_cmtimeToSeconds(duration);
                } else if ([clip respondsToSelector:NSSelectorFromString(@"clippedRange")]) {
                    SpliceKit_CMTimeRange range = ((SpliceKit_CMTimeRange (*)(id, SEL))STRET_MSG)(
                        clip, NSSelectorFromString(@"clippedRange"));
                    durationSec = SpliceKit_cmtimeToSeconds(range.duration);
                } else if ([clip respondsToSelector:NSSelectorFromString(@"unclippedRange")]) {
                    SpliceKit_CMTimeRange range = ((SpliceKit_CMTimeRange (*)(id, SEL))STRET_MSG)(
                        clip, NSSelectorFromString(@"unclippedRange"));
                    durationSec = SpliceKit_cmtimeToSeconds(range.duration);
                } else if ([clip respondsToSelector:NSSelectorFromString(@"mediaRange")]) {
                    SpliceKit_CMTimeRange range = ((SpliceKit_CMTimeRange (*)(id, SEL))STRET_MSG)(
                        clip, NSSelectorFromString(@"mediaRange"));
                    durationSec = SpliceKit_cmtimeToSeconds(range.duration);
                }
                if (durationSec <= 0.050) continue;

                NSString *clipClassName = NSStringFromClass([clip class]);
                BOOL needsURL = hasContainedItems || [clipClassName containsString:@"Sequence"] ||
                    [clipClassName containsString:@"Project"];
                [clipPool addObject:[@{
                    @"clip": clip,
                    @"pointerKey": pointerKey,
                    @"name": SpliceKit_displayNameForItem(clip),
                    @"event": browserEventName,
                    @"durationSeconds": @(durationSec),
                    @"needsURL": @(needsURL),
                } mutableCopy]];
            }
        }
    }
    candidates->timeline = timeline;
    candidates->sequence = sequence;
    candidates->frameDuration = frameDuration;
    candidates->sequenceName = SpliceKit_displayNameForItem(sequence);
    candidates->sourceEntry = sourceEntry;
    candidates->sourceItem = sourceItem;
    candidates->sourceClipRange = sourceClipRange;
    candidates->tempo = tempo;
    candidates->sourceDuration = sourceDuration;
    candidates->sortedBoundaries = sortedBoundaries;
    candidates->library = library;
    candidates->targetEvent = targetEvent;
    candidates->targetEventName = targetEventName;
    candidates->clipPool = clipPool;
    return nil;
}

NSDictionary *SpliceKit_resolveAssemblyCandidates(const SpliceKit_AssemblyOptions *options,
    SpliceKit_AssemblyCandidates *candidates) {
    BOOL native = [options->buildMode isEqualToString:@"native"];
    BOOL nativeBuild = native && !options->dryRun;
    BOOL projectPool = options->clipSourceProjectName.length > 0;
    SpliceKit_BrowserClipLookup *lookup = &candidates->browserLookup;
    lookup->deadline = NSProcessInfo.processInfo.systemUptime + 20;
    lookup->urlsByClip = [NSMapTable mapTableWithKeyOptions:NSPointerFunctionsObjectPointerPersonality
                                             valueOptions:NSPointerFunctionsStrongMemory];
    lookup->firstClipByURL = [NSMutableDictionary dictionary];
    NSDictionary *timeout = @{@"error": @"Timed out resolving assembly media URLs; no changes were made"};
    NSString *sourceURL = SpliceKit_assemblyMediaURLForClip(lookup, candidates->sourceItem);
    if (lookup->stopped) return timeout;

    __block id songClip = nil;
    if (nativeBuild && options->includeAudio) {
        NSString *name = candidates->sourceEntry[@"name"];
        songClip = SpliceKit_findBrowserClipMatchingMediaURL(lookup, sourceURL, name);
        if (lookup->stopped) return timeout;
        if (!songClip && sourceURL.length) songClip = SpliceKit_findBrowserClipMatchingMediaURL(lookup, nil, name);
    } else if (!native && options->includeAudio && !options->dryRun && !sourceURL.length) {
        id songBrowserClip = SpliceKit_findBrowserClipMatchingMediaURL(lookup, nil, candidates->sourceEntry[@"name"]);
        sourceURL = SpliceKit_assemblyMediaURLForClip(lookup, songBrowserClip);
        if (lookup->stopped) return timeout;
    }

    NSMutableArray *pool = [NSMutableArray arrayWithCapacity:candidates->clipPool.count];
    for (NSMutableDictionary *entry in candidates->clipPool) {
        @autoreleasepool {
            id clip = entry[@"clip"];
            NSString *url = SpliceKit_assemblyMediaURLForClip(lookup, clip);
            if (lookup->stopped) return timeout;
            if (!url) continue;
            if (url.length && ([url isEqualToString:sourceURL] || SpliceKit_mediaURLLooksAudioOnly(url))) continue;
            if (!url.length && [entry[@"needsURL"] boolValue]) continue;
            entry[@"mediaURL"] = url;
            [entry removeObjectForKey:@"needsURL"];
            if (projectPool) {
                id browserClip = SpliceKit_findBrowserClipMatchingMediaURL(lookup, url, entry[@"name"]);
                if (lookup->stopped) return timeout;
                if (!browserClip && url.length) {
                    browserClip = SpliceKit_findBrowserClipMatchingMediaURL(lookup, nil, entry[@"name"]);
                }
                if (browserClip) entry[@"browserClip"] = browserClip;
            }
            [pool addObject:entry];
        }
    }

    if (nativeBuild || projectPool) {
        // The RPC may time out while this block runs. Never write through a pointer to its stack.
        id sourceItem = candidates->sourceItem;
        BOOL includeAudio = options->includeAudio;
        __block NSArray *prepared = nil;
        SpliceKit_executeOnMainThread(^{
            NSMutableArray *usable = [NSMutableArray arrayWithCapacity:pool.count];
            if (nativeBuild && includeAudio && !songClip) songClip = SpliceKit_assemblyOrganizerItem(sourceItem);
            for (NSMutableDictionary *entry in pool) {
                id browserClip = entry[@"browserClip"];
                id clip = browserClip ?: entry[@"clip"];
                if (browserClip && [browserClip respondsToSelector:@selector(duration)]) {
                    SpliceKit_CMTime duration = ((SpliceKit_CMTime (*)(id, SEL))STRET_MSG)(browserClip, @selector(duration));
                    double seconds = SpliceKit_cmtimeToSeconds(duration);
                    if (seconds > [entry[@"durationSeconds"] doubleValue]) entry[@"durationSeconds"] = @(seconds);
                }
                if (nativeBuild && projectPool && !browserClip) clip = SpliceKit_assemblyOrganizerItem(clip);
                if (!clip) continue;
                entry[@"handle"] = SpliceKit_storeHandle(clip) ?: @"";
                [entry removeObjectForKey:@"browserClip"];
                [usable addObject:entry];
            }
            prepared = usable;
        });
        if (!prepared) return @{@"error": @"Could not prepare browser clips for beat assembly"};
        candidates->clipPool = prepared;
    } else {
        for (NSMutableDictionary *entry in pool) entry[@"handle"] = SpliceKit_storeHandle(entry[@"clip"]) ?: @"";
        candidates->clipPool = pool;
    }
    if (candidates->clipPool.count == 0) {
        return @{@"error": projectPool ? @"No eligible source clips found in the requested clipSourceProjectName"
                                     : @"No browser clips found for random beat assembly"};
    }
    if (nativeBuild && options->includeAudio && !songClip) {
        return @{@"error": @"Couldn't resolve the selected beat source song for native insertion"};
    }
    candidates->sourceMediaURL = sourceURL;
    candidates->sourceInsertObject = songClip;
    return nil;
}
