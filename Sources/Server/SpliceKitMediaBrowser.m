//
//  SpliceKitMediaBrowser.m
//  Lists browser clips and places their media ranges in the timeline.
//

#import "SpliceKitServerInternal.h"

#pragma mark - Browser Clip Handlers
//
// Access clips in the event browser (source media, not timeline items).
//

// List clips available in the event browser
// The clips the browser shows for an event. Flexo leaves hidden owned clips out of displayOwnedClips.
static NSArray *SpliceKit_browserClipsInEvent(id event) {
    for (NSString *name in @[@"displayOwnedClips", @"ownedClips", @"childItems", @"items"]) {
        SEL selector = NSSelectorFromString(name);
        if (![event respondsToSelector:selector]) continue;
        id clips = ((id (*)(id, SEL))objc_msgSend)(event, selector);
        if ([clips isKindOfClass:[NSSet class]]) return [(NSSet *)clips allObjects];
        return [clips isKindOfClass:[NSArray class]] ? clips : @[];
    }
    return @[];
}

NSDictionary *SpliceKit_handleBrowserListClips(NSDictionary *params) {
    SpliceKit_QueryPage page;
    NSString *error = SpliceKit_parseQueryPage(params,
        QueryIndex | QueryEvent | QueryClass | QueryName | QueryDuration | QueryHandle, NO, NSUIntegerMax, &page);
    if (error) return @{@"error": error};

    NSString *nameFilter = params[@"name"];
    if (nameFilter && ![nameFilter isKindOfClass:[NSString class]]) return @{@"error": @"name must be a string"};
    nameFilter = nameFilter.lowercaseString;
    NSString *eventFilter = [params[@"event"] isKindOfClass:[NSString class]] ? [params[@"event"] lowercaseString] : nil;
    BOOL needsClipName = nameFilter.length > 0 || (page.fields & QueryName);
    BOOL needsEventName = eventFilter.length > 0 || (page.fields & QueryEvent);
    __block NSDictionary *result = nil;

    SpliceKit_executeOnMainThread(^{
        @try {
            // Get active library -> events -> clips
            id libs = SpliceKit_activeLibraries();
            if (![libs isKindOfClass:[NSArray class]] || [(NSArray *)libs count] == 0) {
                result = @{@"error": @"No active library"};
                return;
            }

            id library = [(NSArray *)libs firstObject];

            // Get events from library — events are FFFolder objects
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

            NSMutableArray *allClips = [NSMutableArray array];
            NSUInteger clipIndex = 0;
            NSUInteger skip = page.offset;
            for (id event in (NSArray *)events) {
                @autoreleasepool {
                    NSString *eventName = @"";
                    if (needsEventName && [event respondsToSelector:@selector(displayName)]) {
                        eventName = ((id (*)(id, SEL))objc_msgSend)(event, @selector(displayName)) ?: @"";
                    }
                    if (eventFilter.length > 0 && ![[eventName lowercaseString] containsString:eventFilter]) continue;

                    NSArray *clipArray = SpliceKit_browserClipsInEvent(event);
                    NSUInteger clipCount = clipArray.count;
                    if (nameFilter.length == 0 && skip >= clipCount) {
                        skip -= clipCount;
                        clipIndex += clipCount;
                        continue;
                    }
                    NSUInteger first = 0;
                    if (nameFilter.length == 0) {
                        first = skip;
                        clipIndex += skip;
                        skip = 0;
                    }
                    for (NSUInteger i = first; i < clipCount && allClips.count < page.limit; i++) {
                        @autoreleasepool {
                            id clip = clipArray[i];
                            NSUInteger index = clipIndex++;
                            id name = nil;
                            if (needsClipName && [clip respondsToSelector:@selector(displayName)]) {
                                name = ((id (*)(id, SEL))objc_msgSend)(clip, @selector(displayName)) ?: @"";
                            }
                            if (nameFilter.length > 0 && (![name isKindOfClass:[NSString class]] ||
                                ![[name lowercaseString] containsString:nameFilter])) continue;
                            if (skip > 0) { skip--; continue; }

                            NSMutableDictionary *info = [NSMutableDictionary dictionary];
                            if (page.fields & QueryIndex) info[@"index"] = @(index);
                            if (page.fields & QueryEvent) info[@"event"] = eventName;
                            if (page.fields & QueryClass) info[@"class"] = NSStringFromClass([clip class]);
                            if ((page.fields & QueryName) && name) info[@"name"] = name;
                            if (page.fields & QueryDuration) {
                                if ([clip respondsToSelector:@selector(duration)]) {
                                    SpliceKit_CMTime d = ((SpliceKit_CMTime (*)(id, SEL))STRET_MSG)(clip, @selector(duration));
                                    info[@"duration"] = SpliceKit_serializeCMTime(d);
                                } else {
                                    SEL rangeSel = @selector(clippedRange);
                                    if (![clip respondsToSelector:rangeSel]) rangeSel = @selector(unclippedRange);
                                    if ([clip respondsToSelector:rangeSel]) {
                                        SpliceKit_CMTimeRange r =
                                            ((SpliceKit_CMTimeRange (*)(id, SEL))STRET_MSG)(clip, rangeSel);
                                        info[@"duration"] = SpliceKit_serializeCMTime(r.duration);
                                    }
                                }
                            }
                            if (page.fields & QueryHandle) info[@"handle"] = SpliceKit_storeHandle(clip);
                            [allClips addObject:info];
                        }
                    }
                }
                if (allClips.count == page.limit) break;
            }

            result = @{@"clips": allClips, @"count": @(allClips.count)};
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result ?: @{@"error": @"Failed to list browser clips"};
}

@protocol SpliceKit_MediaPasteboard
- (instancetype)initWithName:(NSString *)name;
- (BOOL)writeRangesOfMedia:(NSArray *)ranges options:(NSDictionary *)options;
@end

@protocol SpliceKit_PasteboardEditing
- (void)appendWithPasteboard:(NSString *)name trackType:(NSString *)trackType;
- (void)insertWithPasteboard:(NSString *)name backtimed:(BOOL)backtimed trackType:(NSString *)trackType;
- (void)anchorWithPasteboard:(NSString *)name backtimed:(BOOL)backtimed trackType:(NSString *)trackType;
@end

id SpliceKit_mediaRangeObject(id clip, SpliceKit_CMTimeRange range) {
    Class rangeClass = objc_getClass("FigTimeRangeAndObject");
    SEL selector = NSSelectorFromString(@"rangeAndObjectWithRange:andObject:");
    if (!clip || ![(id)rangeClass respondsToSelector:selector]) return nil;
    return ((id (*)(id, SEL, SpliceKit_CMTimeRange, id))objc_msgSend)((id)rangeClass, selector, range, clip);
}

// Items in the primary storyline, or the items connected to them.
static NSUInteger SpliceKit_placedItemCount(id timeline, BOOL connected) {
    id sequence = ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence));
    id primary = [sequence respondsToSelector:@selector(primaryObject)]
        ? ((id (*)(id, SEL))objc_msgSend)(sequence, @selector(primaryObject)) : nil;
    if (![primary respondsToSelector:@selector(containedItems)]) return 0;
    NSArray *items = ((id (*)(id, SEL))objc_msgSend)(primary, @selector(containedItems));
    if (!connected) return items.count;

    NSUInteger count = 0;
    SEL anchoredSel = @selector(anchoredItems);
    for (id item in items) {
        if ([item respondsToSelector:anchoredSel]) {
            count += [((id (*)(id, SEL))objc_msgSend)(item, anchoredSel) count];
        }
    }
    return count;
}

// Final Cut Pro extends the storyline with a gap for each clip connected past its end, and rebuilds
// every anchor there each time. Returns the part of that gap needed before the last clip starts;
// Final Cut Pro adds the rest. Invalid when no gap is needed.
static CMTimeRange SpliceKit_gapBeforeLastConnectedClip(id timeline, id primary, NSArray *ranges) {
    SEL clippedSel = @selector(clippedRange), rangeSel = @selector(range);
    CMTime frame = SpliceKit_readEditTime(((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence)),
                                          @selector(frameDuration));
    CMTime start = SpliceKit_readEditTime(timeline, @selector(playheadTime));
    if (!CMTIME_IS_NUMERIC(frame) || frame.value <= 0 || !CMTIME_IS_NUMERIC(start) ||
        ![primary respondsToSelector:clippedSel]) return kCMTimeRangeInvalid;
    CMTimeRange storyline = ((CMTimeRange (*)(id, SEL))STRET_MSG)(primary, clippedSel);
    CMTime end = CMTimeRangeGetEnd(storyline);
    if (!CMTIME_IS_NUMERIC(end) || CMTimeCompare(start, storyline.start) < 0 ||
        CMTimeCompare(start, end) > 0) return kCMTimeRangeInvalid;

    // Whole frames, rounded down: a gap that is too short is completed, one too long would remain.
    int64_t frames = 0;
    for (NSUInteger i = 0; i + 1 < ranges.count; i++) {
        if (![ranges[i] respondsToSelector:rangeSel]) return kCMTimeRangeInvalid;
        CMTime duration = ((CMTimeRange (*)(id, SEL))STRET_MSG)(ranges[i], rangeSel).duration;
        frames += CMTimeConvertScale(CMTimeMultiplyByRatio(duration, frame.timescale, (int32_t)frame.value),
                                     1, kCMTimeRoundingMethod_RoundTowardZero).value;
    }
    CMTime gap = CMTimeConvertScale(
        CMTimeSubtract(CMTimeAdd(start, CMTimeMake(frames * frame.value, frame.timescale)), end),
        frame.timescale, kCMTimeRoundingMethod_RoundTowardZero);
    gap.value -= gap.value % frame.value;
    return gap.value > 0 ? CMTimeRangeMake(end, gap) : kCMTimeRangeInvalid;
}

static void SpliceKit_connectPasteboard(id<SpliceKit_PasteboardEditing> editor, NSString *pasteboard,
                                        NSString *trackType, NSArray *ranges, NSUInteger expected) {
    id timeline = editor;
    id sequence = ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence));
    id primary = [timeline respondsToSelector:@selector(rootItem)]
        ? ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(rootItem)) : nil;
    SEL gapSel = @selector(insertGap:ofDuration:rootItem:);
    SEL beginSel = @selector(actionBegin:animationHint:deferUpdates:);
    SEL endSel = @selector(actionEnd:save:error:);
    CMTimeRange gap = primary && [sequence respondsToSelector:gapSel] &&
        [sequence respondsToSelector:beginSel] && [sequence respondsToSelector:endSel]
        ? SpliceKit_gapBeforeLastConnectedClip(timeline, primary, ranges) : kCMTimeRangeInvalid;
    if (!CMTIMERANGE_IS_VALID(gap)) {
        [editor anchorWithPasteboard:pasteboard backtimed:NO trackType:trackType];
        return;
    }

    NSString *name = @"Connect to Primary Storyline";
    BOOL placed = NO;
    ((void (*)(id, SEL, id, id, BOOL))objc_msgSend)(sequence, beginSel, name, nil, YES);
    @try {
        ((BOOL (*)(id, SEL, CMTime, CMTime, id))objc_msgSend)(sequence, gapSel, gap.start, gap.duration, primary);
        [editor anchorWithPasteboard:pasteboard backtimed:NO trackType:trackType];
        placed = SpliceKit_placedItemCount(timeline, YES) >= expected;
    } @finally {
        ((BOOL (*)(id, SEL, id, BOOL, NSError **))objc_msgSend)(sequence, endSel, name, placed, nil);
    }
}

// Place every range with one native edit, so any number of clips is one undo step.
// A private pasteboard leaves the user's clipboard alone.
NSString *SpliceKit_placeMediaRanges(id timeline, NSArray *ranges,
                                            SpliceKit_MediaPlacement placement, NSString *trackType) {
    SEL editSel = placement == SpliceKit_MediaPlacementAppend ? @selector(appendWithPasteboard:trackType:)
        : placement == SpliceKit_MediaPlacementInsert ? @selector(insertWithPasteboard:backtimed:trackType:)
        : @selector(anchorWithPasteboard:backtimed:trackType:);
    if (![timeline respondsToSelector:editSel]) {
        return [NSString stringWithFormat:@"Timeline does not support %@", NSStringFromSelector(editSel)];
    }

    NSPasteboard *pasteboard = [NSPasteboard pasteboardWithUniqueName];
    @try {
        id<SpliceKit_MediaPasteboard> media =
            [(id<SpliceKit_MediaPasteboard>)[objc_getClass("FFPasteboard") alloc] initWithName:pasteboard.name];
        if (![media writeRangesOfMedia:ranges options:nil]) {
            return @"Final Cut Pro could not write the clips to a pasteboard";
        }

        BOOL connected = placement == SpliceKit_MediaPlacementConnect;
        NSUInteger expected = SpliceKit_placedItemCount(timeline, connected) + ranges.count;
        id<SpliceKit_PasteboardEditing> editor = timeline;
        switch (placement) {
            case SpliceKit_MediaPlacementAppend:
                [editor appendWithPasteboard:pasteboard.name trackType:trackType];
                break;
            case SpliceKit_MediaPlacementInsert:
                [editor insertWithPasteboard:pasteboard.name backtimed:NO trackType:trackType];
                break;
            case SpliceKit_MediaPlacementConnect:
                SpliceKit_connectPasteboard(editor, pasteboard.name, trackType, ranges, expected);
                break;
        }
        // An insert inside a clip also splits it, so the count can exceed the expectation.
        if (SpliceKit_spinUntil(0.75, ^BOOL{
            return SpliceKit_placedItemCount(timeline, connected) >= expected;
        })) return nil;

        for (NSWindow *window in NSApp.windows) {
            if (!window.attachedSheet) continue;
            return @"Final Cut Pro is waiting for an answer in a dialog, such as the project settings for a "
                   @"nonstandard video size. Close it, set the project's format, and try again.";
        }
        return @"Final Cut Pro did not add the clips to the timeline";
    } @finally {
        [pasteboard releaseGlobally];
    }
}

// Clips in the order browser.listClips numbers them.
static NSArray *SpliceKit_browserClipsInFirstLibrary(void) {
    NSMutableArray *clips = [NSMutableArray array];
    id libraries = SpliceKit_activeLibraries();
    id library = [libraries isKindOfClass:[NSArray class]] ? [(NSArray *)libraries firstObject] : nil;
    if (![library respondsToSelector:@selector(events)]) return clips;
    for (id event in ((id (*)(id, SEL))objc_msgSend)(library, @selector(events))) {
        [clips addObjectsFromArray:SpliceKit_browserClipsInEvent(event)];
    }
    return clips;
}

static BOOL SpliceKit_isOwnedBrowserClip(id clip, NSArray *libraries) {
    // A timeline item can expose the same range methods as a browser clip.
    if (![clip respondsToSelector:@selector(mediaRange)]) return NO;
    id project = [clip respondsToSelector:@selector(project)]
        ? ((id (*)(id, SEL))objc_msgSend)(clip, @selector(project)) : nil;
    if ([project respondsToSelector:@selector(ownedClips)] && [project respondsToSelector:@selector(library)]) {
        id library = ((id (*)(id, SEL))objc_msgSend)(project, @selector(library));
        if (!library || !libraries.count || [libraries indexOfObjectIdenticalTo:library] == NSNotFound) return NO;

        id owned = ((id (*)(id, SEL))objc_msgSend)(project, @selector(ownedClips));
        if ([owned isKindOfClass:[NSSet class]]) return [(NSSet *)owned member:clip] == clip;
        if ([owned isKindOfClass:[NSArray class]]) return [(NSArray *)owned indexOfObjectIdenticalTo:clip] != NSNotFound;
    }

    for (id library in libraries) {
        if (![library respondsToSelector:@selector(events)]) continue;
        for (id event in ((id (*)(id, SEL))objc_msgSend)(library, @selector(events))) {
            if ([SpliceKit_browserClipsInEvent(event) indexOfObjectIdenticalTo:clip] != NSNotFound) return YES;
        }
    }
    return NO;
}

static id SpliceKit_resolveBrowserClip(NSDictionary *spec, NSArray * __strong *browserClips,
                                      NSArray * __strong *libraries, NSString **error) {
    if (spec[@"handle"]) {
        NSString *handle = SpliceKit_jsonString(spec[@"handle"]);
        id clip = handle.length ? SpliceKit_resolveHandle(handle) : nil;
        if (clip) {
            if (!*libraries) *libraries = SpliceKit_activeLibraries() ?: @[];
            if (SpliceKit_isOwnedBrowserClip(clip, *libraries)) return clip;
        }
        *error = @"handle must refer to a clip owned by an open library's event browser";
        return nil;
    }

    NSNumber *index = SpliceKit_jsonNumber(spec[@"index"]);
    NSString *name = SpliceKit_jsonString(spec[@"name"]);
    if ((spec[@"index"] && (!index || index.doubleValue < 0 || index.doubleValue != floor(index.doubleValue))) ||
        (spec[@"name"] && !name.length)) {
        *error = @"index must be a non-negative integer and name must be a non-empty string";
        return nil;
    }
    if (!index && !name) return nil;

    if (!*browserClips) *browserClips = SpliceKit_browserClipsInFirstLibrary();
    if (index && index.doubleValue < (*browserClips).count) {
        return (*browserClips)[index.unsignedIntegerValue];
    }
    if (!name) return nil;
    for (id candidate in *browserClips) {
        if ([SpliceKit_displayNameForItem(candidate) localizedCaseInsensitiveContainsString:name]) return candidate;
    }
    return nil;
}

// `start` and `end` are optional seconds from the beginning of the clip.
static id SpliceKit_browserMediaRange(id clip, NSDictionary *spec, NSString **outError) {
    if (![clip respondsToSelector:@selector(mediaRange)]) {
        *outError = @"The browser item is not a media clip";
        return nil;
    }
    SpliceKit_CMTimeRange range = SpliceKit_clipRangeForItem(clip);
    if (range.duration.timescale <= 0 || range.duration.value <= 0) {
        *outError = @"Clip has no media range";
        return nil;
    }
    if (spec[@"start"] || spec[@"end"]) {
        double duration = (double)range.duration.value / range.duration.timescale;
        double start = [spec[@"start"] doubleValue];
        double end = spec[@"end"] ? [spec[@"end"] doubleValue] : duration;
        if (!(start >= 0.0 && end > start && end <= duration + 0.001)) {
            *outError = [NSString stringWithFormat:@"start and end must be within the clip (0 to %.3f seconds)", duration];
            return nil;
        }
        range.duration = SpliceKit_makeCMTimeWithTimescale(MIN(end, duration) - start, range.duration.timescale);
        range.start = SpliceKit_addSecondsToCMTime(range.start, start);
    }
    id mediaRange = SpliceKit_mediaRangeObject(clip, range);
    if (!mediaRange) *outError = @"FigTimeRangeAndObject unavailable";
    return mediaRange;
}

// Place one clip (handle, index or name) or, with `clips`, several in order as one edit.
static NSDictionary *SpliceKit_handleBrowserPlaceClip(NSDictionary *params,
                                                      SpliceKit_MediaPlacement placement,
                                                      NSString *actionName) {
    NSArray *specs = params[@"clips"] ?: @[params ?: @{}];
    if (![specs isKindOfClass:[NSArray class]] || specs.count == 0) {
        return @{@"error": @"clips must be a non-empty array of {handle, index or name, start?, end?}"};
    }

    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            // Resolve everything first: a bad entry must not leave a partial edit.
            NSMutableArray *ranges = [NSMutableArray arrayWithCapacity:specs.count];
            NSArray *browserClips = nil;
            NSArray *libraries = nil;
            id firstClip = nil;
            for (NSUInteger i = 0; i < specs.count; i++) {
                NSDictionary *spec = specs[i];
                NSString *error = nil;
                id clip = [spec isKindOfClass:[NSDictionary class]]
                    ? SpliceKit_resolveBrowserClip(spec, &browserClips, &libraries, &error) : nil;
                id range = clip ? SpliceKit_browserMediaRange(clip, spec, &error) : nil;
                if (!range) {
                    error = error ?: @"Clip not found. Provide handle, index, or name.";
                    result = @{@"error": params[@"clips"]
                        ? [NSString stringWithFormat:@"clips[%lu]: %@", (unsigned long)i, error] : error};
                    return;
                }
                if (!firstClip) firstClip = clip;
                [ranges addObject:range];
            }

            id timelineModule = SpliceKit_getActiveTimelineModule();
            if (!timelineModule) {
                result = @{@"error": @"No active timeline module. Is a project open?"};
                return;
            }
            SpliceKit_sendTimelineSimpleAction(timelineModule, @"deselectAll:");
            SEL rangesSel = @selector(selectedRangesOfMedia);
            if ([timelineModule respondsToSelector:@selector(selectedItems)] &&
                [timelineModule respondsToSelector:rangesSel]) {
                SpliceKit_spinUntil(0.05, ^BOOL{
                    id items = ((id (*)(id, SEL))objc_msgSend)(timelineModule, @selector(selectedItems));
                    id selected = ((id (*)(id, SEL))objc_msgSend)(timelineModule, rangesSel);
                    return [items count] == 0 && [selected count] == 0;
                });
            }

            NSString *error = SpliceKit_placeMediaRanges(timelineModule, ranges, placement, @"all");
            result = error ? @{@"error": error} : @{
                @"status": @"ok",
                @"action": actionName,
                @"clip": SpliceKit_displayNameForItem(firstClip),
                @"count": @(ranges.count),
                @"placementVerified": @YES,
            };
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result ?: @{@"error": @"Failed to place browser clip"};
}

// Append clips from the event browser to the timeline
NSDictionary *SpliceKit_handleBrowserAppendClip(NSDictionary *params) {
    return SpliceKit_handleBrowserPlaceClip(params, SpliceKit_MediaPlacementAppend, @"appendToStoryline");
}

// Insert clips from the event browser at the current playhead
NSDictionary *SpliceKit_handleBrowserInsertClip(NSDictionary *params) {
    return SpliceKit_handleBrowserPlaceClip(params, SpliceKit_MediaPlacementInsert, @"insertAtPlayhead");
}

NSDictionary *SpliceKit_handleBrowserConnectClip(NSDictionary *params) {
    return SpliceKit_handleBrowserPlaceClip(params, SpliceKit_MediaPlacementConnect, @"connectAbovePlayhead");
}
