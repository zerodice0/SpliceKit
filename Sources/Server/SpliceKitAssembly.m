//
//  SpliceKitAssembly.m
//  Projects assembled from browser clips cut to a beat grid.
//

#import "SpliceKitServerInternal.h"

// Helper: build a CMTime from seconds at timescale 600
SpliceKit_CMTime SpliceKit_cmtimeFromSeconds(double seconds) {
    SpliceKit_CMTime t;
    t.value = (int64_t)(seconds * 600.0);
    t.timescale = 600;
    t.flags = 1; // kCMTimeFlags_Valid
    t.epoch = 0;
    return t;
}

// Helper: convert CMTime to double seconds
double SpliceKit_cmtimeToSeconds(SpliceKit_CMTime t) {
    if (t.timescale <= 0) return 0.0;
    return (double)t.value / (double)t.timescale;
}

static NSString *SpliceKit_escapeXMLString(NSString *value) {
    NSString *escaped = value ?: @"";
    escaped = [escaped stringByReplacingOccurrencesOfString:@"&" withString:@"&amp;"];
    escaped = [escaped stringByReplacingOccurrencesOfString:@"\"" withString:@"&quot;"];
    escaped = [escaped stringByReplacingOccurrencesOfString:@"<" withString:@"&lt;"];
    escaped = [escaped stringByReplacingOccurrencesOfString:@">" withString:@"&gt;"];
    return escaped;
}

static NSString *SpliceKit_fcpxmlTimeString(double seconds, SpliceKit_CMTime frameDuration) {
    if (!isfinite(seconds) || seconds <= 0.000001) return @"0s";
    if (frameDuration.timescale <= 0 || frameDuration.value <= 0) {
        long long millis = llround(seconds * 1000.0);
        return [NSString stringWithFormat:@"%lld/1000s", millis];
    }

    double frameSeconds = SpliceKit_secondsFromTime(frameDuration);
    long long frames = llround(seconds / MAX(frameSeconds, 0.000001));
    long long value = frames * frameDuration.value;
    if (value == 0) value = frameDuration.value;
    return [NSString stringWithFormat:@"%lld/%ds", value, frameDuration.timescale];
}

static NSString *SpliceKit_fcpxmlTimeStringForFrameCount(long long frameCount,
                                                         SpliceKit_CMTime frameDuration) {
    if (frameCount <= 0) return @"0s";
    long long value = frameCount * frameDuration.value;
    return [NSString stringWithFormat:@"%lld/%ds", value, frameDuration.timescale];
}

static NSString *SpliceKit_buildRandomClipAssemblyFCPXML(NSArray<NSMutableDictionary *> *plan,
                                                         NSString *projectName,
                                                         NSString *eventName,
                                                         SpliceKit_CMTime frameDuration,
                                                         NSString *songMediaURL,
                                                         long long totalDurationFrames,
                                                         NSString **errorOut) {
    NSMutableDictionary<NSString *, NSDictionary *> *mediaResources = [NSMutableDictionary dictionary];
    NSInteger resourceIndex = 0;

    for (NSMutableDictionary *entry in plan) {
        if (![entry[@"status"] isEqualToString:@"planned"]) continue;

        NSString *mediaURL = [entry[@"mediaURL"] isKindOfClass:[NSString class]] ? entry[@"mediaURL"] : @"";
        if (mediaURL.length == 0) {
            NSString *clipHandle = [entry[@"clipHandle"] isKindOfClass:[NSString class]] ? entry[@"clipHandle"] : @"";
            id browserClip = clipHandle.length > 0 ? SpliceKit_resolveHandle(clipHandle) : nil;
            mediaURL = SpliceKit_getMediaURLForClip(browserClip) ?: @"";
            if (mediaURL.length > 0) entry[@"mediaURL"] = mediaURL;
        }
        if (mediaURL.length == 0) {
            if (errorOut) {
                *errorOut = [NSString stringWithFormat:@"Clip '%@' is missing a browser media URL, so it cannot be assembled via FCPXML",
                             entry[@"clipName"] ?: @"Clip"];
            }
            return nil;
        }
        if (!mediaResources[mediaURL]) {
            mediaResources[mediaURL] = @{
                @"id": [NSString stringWithFormat:@"r%ld", (long)++resourceIndex],
                @"url": mediaURL,
            };
        }
    }

    if (songMediaURL.length == 0 && totalDurationFrames > 0) {
        if (errorOut) *errorOut = @"The selected song does not expose a media URL, so it cannot be attached in the FCPXML build";
        return nil;
    }

    NSString *uid = [[[NSUUID UUID] UUIDString] substringToIndex:8];
    NSString *formatId = [NSString stringWithFormat:@"fmt_%@", uid];
    NSString *frameDurationString = SpliceKit_fcpxmlTimeStringForFrameCount(1, frameDuration);
    NSString *sequenceDurationString = SpliceKit_fcpxmlTimeStringForFrameCount(totalDurationFrames, frameDuration);
    NSString *escapedProject = SpliceKit_escapeXMLString(projectName ?: @"Beat Random Cut");
    NSString *escapedEvent = SpliceKit_escapeXMLString(eventName.length > 0 ? eventName : @"SpliceKit Tests");

    NSMutableString *xml = [NSMutableString string];
    [xml appendString:@"<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"];
    [xml appendString:@"<!DOCTYPE fcpxml>\n\n"];
    [xml appendString:@"<fcpxml version=\"1.14\">\n"];
    [xml appendString:@"    <resources>\n"];
    [xml appendFormat:@"        <format id=\"%@\" name=\"FFVideoFormatCustom\" frameDuration=\"%@\" width=\"1920\" height=\"1080\"/>\n",
                      formatId, frameDurationString];

    for (NSString *urlKey in mediaResources) {
        NSDictionary *res = mediaResources[urlKey];
        [xml appendFormat:@"        <asset id=\"%@\" name=\"%@\" hasVideo=\"1\" format=\"%@\" hasAudio=\"1\" videoSources=\"1\" audioSources=\"1\" audioChannels=\"2\" audioRate=\"48000\">\n",
                          res[@"id"], res[@"id"], formatId];
        [xml appendFormat:@"            <media-rep kind=\"original-media\" src=\"%@\"/>\n",
                          SpliceKit_escapeXMLString(res[@"url"])];
        [xml appendString:@"        </asset>\n"];
    }

    if (songMediaURL.length > 0) {
        [xml appendString:@"        <asset id=\"song_audio\" name=\"Music\" hasAudio=\"1\" audioSources=\"1\" audioChannels=\"2\" audioRate=\"48000\">\n"];
        [xml appendFormat:@"            <media-rep kind=\"original-media\" src=\"%@\"/>\n",
                          SpliceKit_escapeXMLString(songMediaURL)];
        [xml appendString:@"        </asset>\n"];
    }

    [xml appendString:@"    </resources>\n"];
    [xml appendString:@"    <library>\n"];
    [xml appendFormat:@"        <event name=\"%@\">\n", escapedEvent];
    [xml appendFormat:@"            <project name=\"%@\">\n", escapedProject];
    [xml appendFormat:@"                <sequence format=\"%@\" duration=\"%@\" tcStart=\"0s\" tcFormat=\"NDF\" audioLayout=\"stereo\" audioRate=\"48k\">\n",
                      formatId, sequenceDurationString];
    [xml appendString:@"                    <spine>\n"];

    BOOL attachedSong = NO;
    for (NSMutableDictionary *entry in plan) {
        long long offsetFrames = [entry[@"timelineOffsetFrames"] longLongValue];
        long long durationFrames = [entry[@"durationFrames"] longLongValue];
        NSString *offsetString = SpliceKit_fcpxmlTimeStringForFrameCount(offsetFrames, frameDuration);
        NSString *durationString = SpliceKit_fcpxmlTimeStringForFrameCount(durationFrames, frameDuration);
        NSString *clipName = SpliceKit_escapeXMLString(entry[@"clipName"] ?: @"Clip");
        BOOL addSongChild = (!attachedSong && songMediaURL.length > 0);

        if ([entry[@"status"] isEqualToString:@"gap"]) {
            if (addSongChild) {
                [xml appendFormat:@"                        <gap name=\"%@\" offset=\"%@\" duration=\"%@\">\n",
                                  clipName, offsetString, durationString];
                [xml appendFormat:@"                            <asset-clip ref=\"song_audio\" lane=\"-1\" name=\"Music\" offset=\"0s\" duration=\"%@\" start=\"0s\"/>\n",
                                  sequenceDurationString];
                [xml appendString:@"                        </gap>\n"];
                attachedSong = YES;
            } else {
                [xml appendFormat:@"                        <gap name=\"%@\" offset=\"%@\" duration=\"%@\"/>\n",
                                  clipName, offsetString, durationString];
            }
            continue;
        }

        NSString *mediaURL = entry[@"mediaURL"];
        NSDictionary *resource = mediaResources[mediaURL];
        NSString *inString = SpliceKit_fcpxmlTimeStringForFrameCount([entry[@"inFrames"] longLongValue], frameDuration);

        if (addSongChild) {
            [xml appendFormat:@"                        <asset-clip ref=\"%@\" name=\"%@\" offset=\"%@\" duration=\"%@\" start=\"%@\">\n",
                              resource[@"id"], clipName, offsetString, durationString, inString];
            // Connected clip offset is in parent's local time coordinates.
            // Anchor the song at the parent clip's start (in-point) so it
            // lines up with the parent's first visible frame on the timeline.
            [xml appendFormat:@"                            <asset-clip ref=\"song_audio\" lane=\"-1\" name=\"Music\" offset=\"%@\" duration=\"%@\" start=\"0s\"/>\n",
                              inString, sequenceDurationString];
            [xml appendString:@"                        </asset-clip>\n"];
            attachedSong = YES;
        } else {
            [xml appendFormat:@"                        <asset-clip ref=\"%@\" name=\"%@\" offset=\"%@\" duration=\"%@\" start=\"%@\"/>\n",
                              resource[@"id"], clipName, offsetString, durationString, inString];
        }
    }

    [xml appendString:@"                    </spine>\n"];
    [xml appendString:@"                </sequence>\n"];
    [xml appendString:@"            </project>\n"];
    [xml appendString:@"        </event>\n"];
    [xml appendString:@"    </library>\n"];
    [xml appendString:@"</fcpxml>\n"];
    return xml;
}

double SpliceKit_quantizeSecondsToFrameGrid(double seconds, double frameSeconds) {
    if (!isfinite(seconds) || seconds <= 0.0) return 0.0;
    if (!isfinite(frameSeconds) || frameSeconds <= 0.000001) return seconds;
    long long frames = llround(seconds / frameSeconds);
    return (double)frames * frameSeconds;
}

static BOOL SpliceKit_mediaURLLooksAudioOnly(NSString *urlString) {
    if (urlString.length == 0) return NO;

    NSString *path = [[NSURL URLWithString:urlString] path] ?: urlString;
    NSString *ext = [[path pathExtension] lowercaseString];
    static NSSet<NSString *> *audioExts = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        audioExts = [NSSet setWithArray:@[@"mp3", @"m4a", @"aac", @"wav", @"aif", @"aiff", @"caf", @"flac"]];
    });
    return [audioExts containsObject:ext];
}

static NSArray *SpliceKit_copyBrowserClipsForEvent(id event) {
    if (!event) return @[];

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

    return SpliceKit_mixerArrayFromContainer(clips) ?: @[];
}

SpliceKit_CMTimeRange SpliceKit_clipRangeForItem(id item) {
    SpliceKit_CMTimeRange clipRange = {0};
    if (!item) return clipRange;

    if ([item respondsToSelector:@selector(clippedRange)]) {
        clipRange = ((SpliceKit_CMTimeRange (*)(id, SEL))STRET_MSG)(item, @selector(clippedRange));
    } else if ([item respondsToSelector:@selector(duration)]) {
        SpliceKit_CMTime dur = ((SpliceKit_CMTime (*)(id, SEL))STRET_MSG)(item, @selector(duration));
        clipRange.start = (SpliceKit_CMTime){0, dur.timescale > 0 ? dur.timescale : 6000, 1, 0};
        clipRange.duration = dur;
    }

    if (clipRange.start.timescale <= 0) {
        clipRange.start.timescale = clipRange.duration.timescale > 0 ? clipRange.duration.timescale : 6000;
        clipRange.start.flags = 1;
    }
    if (clipRange.duration.timescale <= 0 && clipRange.duration.value > 0) {
        clipRange.duration.timescale = clipRange.start.timescale > 0 ? clipRange.start.timescale : 6000;
        clipRange.duration.flags = 1;
    }
    return clipRange;
}

typedef struct {
    NSArray *clips;
    NSMapTable<id, NSString *> *urlsByClip;
    NSMutableDictionary<NSString *, NSNumber *> *firstIndexByURL;
    NSMutableIndexSet *pendingURLIndexes;
    NSUInteger nextURLIndex;
} SpliceKit_BrowserClipLookup;

static NSString *SpliceKit_assemblyMediaURLForClip(SpliceKit_BrowserClipLookup *lookup, id clip, BOOL *timedOut) {
    if (timedOut) *timedOut = NO;
    if (!clip) return @"";
    if (!lookup->urlsByClip) {
        lookup->urlsByClip = [NSMapTable mapTableWithKeyOptions:NSPointerFunctionsObjectPointerPersonality
                                                  valueOptions:NSPointerFunctionsStrongMemory];
    }

    NSString *mediaURL = [lookup->urlsByClip objectForKey:clip];
    if (!mediaURL) {
        BOOL lookupTimedOut = NO;
        mediaURL = SpliceKit_getMediaURLForClipWithTimeoutStatus(clip, &lookupTimedOut) ?: @"";
        if (lookupTimedOut) {
            if (timedOut) *timedOut = YES;
        } else {
            [lookup->urlsByClip setObject:mediaURL forKey:clip];
        }
    }
    return mediaURL;
}

static id SpliceKit_findBrowserClipMatchingMediaURL(SpliceKit_BrowserClipLookup *lookup,
                                                       NSString *mediaURL, NSString *fallbackName) {
    BOOL requireURLMatch = mediaURL.length > 0;
    if (!requireURLMatch && fallbackName.length == 0) return nil;

    if (!lookup->clips) {
        NSMutableArray *clips = [NSMutableArray array];
        id libs = SpliceKit_activeLibraries();
        if ([libs isKindOfClass:[NSArray class]]) {
            SEL eventsSel = NSSelectorFromString(@"events");
            for (id library in (NSArray *)libs) {
                if (![library respondsToSelector:eventsSel]) continue;
                id events = ((id (*)(id, SEL))objc_msgSend)(library, eventsSel);
                if (![events isKindOfClass:[NSArray class]]) continue;
                for (id event in (NSArray *)events) {
                    [clips addObjectsFromArray:SpliceKit_copyBrowserClipsForEvent(event)];
                }
            }
        }
        lookup->clips = clips;
    }

    if (requireURLMatch) {
        if (!lookup->firstIndexByURL) lookup->firstIndexByURL = [NSMutableDictionary dictionary];
        NSNumber *match = lookup->firstIndexByURL[mediaURL];
        NSUInteger matchIndex = match ? match.unsignedIntegerValue : NSNotFound;
        NSUInteger retryIndex = lookup->pendingURLIndexes ? lookup->pendingURLIndexes.firstIndex : NSNotFound;

        // Retry earlier timeouts before returning a known match or extending the index.
        while (retryIndex < matchIndex ||
               (matchIndex == NSNotFound && lookup->nextURLIndex < lookup->clips.count)) {
            BOOL retry = retryIndex < matchIndex;
            NSUInteger index;
            if (retry) {
                index = retryIndex;
                retryIndex = [lookup->pendingURLIndexes indexGreaterThanIndex:index];
            } else {
                index = lookup->nextURLIndex++;
            }

            id clip = lookup->clips[index];
            BOOL timedOut = NO;
            NSString *clipURL = SpliceKit_assemblyMediaURLForClip(lookup, clip, &timedOut);
            if (timedOut) {
                if (!retry) {
                    if (!lookup->pendingURLIndexes) lookup->pendingURLIndexes = [NSMutableIndexSet indexSet];
                    [lookup->pendingURLIndexes addIndex:index];
                }
                continue;
            }

            if (retry) [lookup->pendingURLIndexes removeIndex:index];
            if (clipURL.length == 0) continue;
            NSNumber *firstIndex = lookup->firstIndexByURL[clipURL];
            if (!firstIndex || index < firstIndex.unsignedIntegerValue) lookup->firstIndexByURL[clipURL] = @(index);
            if ([clipURL isEqualToString:mediaURL]) return clip;
        }
        return match ? lookup->clips[matchIndex] : nil;
    }

    NSString *lowerFallback = [fallbackName lowercaseString];
    for (id clip in lookup->clips) {
        NSString *clipName = SpliceKit_displayNameForItem(clip);
        if (clipName.length > 0 && [[clipName lowercaseString] containsString:lowerFallback]) return clip;
    }
    return nil;
}

static id SpliceKit_normalizeSourceObjectForInsertion(id sourceObject, SpliceKit_BrowserClipLookup *lookup) {
    if (!sourceObject) return nil;

    SEL mediaRangeSel = NSSelectorFromString(@"mediaRange");
    SEL sequenceSel = NSSelectorFromString(@"sequence");
    SEL organizerItemSel = NSSelectorFromString(@"organizerDataItem");

    // Organizer/browser-backed items respond to sequenceRecord and are acceptable as-is.
    // Raw timeline items (FFAnchoredMediaComponent) also respond to mediaRange/sequence
    // but crash on sequenceRecord, so they must NOT be returned early.
    if ([sourceObject respondsToSelector:mediaRangeSel] &&
        [sourceObject respondsToSelector:sequenceSel] &&
        [sourceObject respondsToSelector:NSSelectorFromString(@"sequenceRecord")]) {
        return sourceObject;
    }

    SEL isMediaRefSel = NSSelectorFromString(@"isMediaRef");
    if ([sourceObject respondsToSelector:organizerItemSel]) {
        @try {
            id organizerItem = ((id (*)(id, SEL))objc_msgSend)(sourceObject, organizerItemSel);
            if (organizerItem && [organizerItem respondsToSelector:isMediaRefSel]) return organizerItem;
        } @catch (NSException *e) {}
    }

    // Timeline-backed items usually need to be promoted through their owning sequence.
    if ([sourceObject respondsToSelector:sequenceSel]) {
        @try {
            id sourceSequence = ((id (*)(id, SEL))objc_msgSend)(sourceObject, sequenceSel);
            if (sourceSequence && [sourceSequence respondsToSelector:organizerItemSel]) {
                id organizerItem = ((id (*)(id, SEL))objc_msgSend)(sourceSequence, organizerItemSel);
                if (organizerItem && [organizerItem respondsToSelector:isMediaRefSel]) return organizerItem;
            }
        } @catch (NSException *e) {}
    }

    // Last resort: find the matching browser clip by media URL or display name.
    NSString *normMediaURL = SpliceKit_assemblyMediaURLForClip(lookup, sourceObject, NULL);
    NSString *normDisplayName = SpliceKit_displayNameForItem(sourceObject);
    id browserClip = SpliceKit_findBrowserClipMatchingMediaURL(lookup, normMediaURL, normDisplayName);
    if (!browserClip && normMediaURL.length > 0 && normDisplayName.length > 0) {
        // URL didn't match (media may be wrapped in a browser sequence). Try name only.
        browserClip = SpliceKit_findBrowserClipMatchingMediaURL(lookup, nil, normDisplayName);
    }
    if (browserClip) return browserClip;

    return sourceObject;
}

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

SpliceKit_CMTime SpliceKit_makeCMTimeWithTimescale(double seconds, int32_t timescale) {
    if (!isfinite(seconds)) seconds = 0.0;
    if (timescale <= 0) timescale = 6000;
    return (SpliceKit_CMTime){
        .value = (int64_t)llround(seconds * (double)timescale),
        .timescale = timescale,
        .flags = 1,
        .epoch = 0,
    };
}

SpliceKit_CMTime SpliceKit_addSecondsToCMTime(SpliceKit_CMTime base, double seconds) {
    double baseSeconds = (base.timescale > 0) ? ((double)base.value / (double)base.timescale) : 0.0;
    int32_t timescale = base.timescale > 0 ? base.timescale : 6000;
    return SpliceKit_makeCMTimeWithTimescale(baseSeconds + seconds, timescale);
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

NSDictionary *SpliceKit_handleAssembleRandomClipsToBeats(NSDictionary *params) {
    NSString *sourceHandle = [params[@"sourceHandle"] isKindOfClass:[NSString class]] ? params[@"sourceHandle"] : nil;
    NSString *sourceProjectName = [params[@"sourceProjectName"] isKindOfClass:[NSString class]] ? params[@"sourceProjectName"] : nil;
    NSString *clipSourceProjectName = [params[@"clipSourceProjectName"] isKindOfClass:[NSString class]] ? params[@"clipSourceProjectName"] : nil;
    NSArray *clipHandles = [params[@"clipHandles"] isKindOfClass:[NSArray class]] ? params[@"clipHandles"] : nil;
    NSString *eventName = [params[@"eventName"] isKindOfClass:[NSString class]] ? params[@"eventName"] : nil;
    NSString *grid = [params[@"grid"] isKindOfClass:[NSString class]] ? [params[@"grid"] lowercaseString] : @"bar";
    NSString *buildMode = [params[@"buildMode"] isKindOfClass:[NSString class]]
        ? [params[@"buildMode"] lowercaseString] : @"native";
    NSString *projectName = [params[@"projectName"] isKindOfClass:[NSString class]]
        ? params[@"projectName"] : @"Beat Random Cut";
    NSInteger segmentMinStep = params[@"segmentMinStep"] ? [params[@"segmentMinStep"] integerValue] : 1;
    NSInteger segmentMaxStep = params[@"segmentMaxStep"] ? [params[@"segmentMaxStep"] integerValue] : segmentMinStep;
    NSInteger maxSegments = params[@"maxSegments"] ? [params[@"maxSegments"] integerValue] : 0;
    long long randomSeed = params[@"randomSeed"] ? [params[@"randomSeed"] longLongValue] : 1337;
    BOOL allowClipReuse = params[@"allowClipReuse"] ? [params[@"allowClipReuse"] boolValue] : YES;
    BOOL includeAudio = params[@"includeAudio"] ? [params[@"includeAudio"] boolValue] : YES;
    BOOL targetCurrentTimeline = params[@"targetCurrentTimeline"] ? [params[@"targetCurrentTimeline"] boolValue] : NO;
    BOOL dryRun = [params[@"dryRun"] boolValue];
    NSDictionary *rawStepWeights = [params[@"stepWeights"] isKindOfClass:[NSDictionary class]]
        ? params[@"stepWeights"] : nil;

    if ([grid isEqualToString:@"random"]) {
        grid = @"beat";
    } else if ([grid isEqualToString:@"random_half"] || [grid isEqualToString:@"random_half_beat"]) {
        grid = @"half_beat";
    } else if ([grid isEqualToString:@"random_quarter"] || [grid isEqualToString:@"random_quarter_beat"]) {
        grid = @"quarter_beat";
    }

    if (![@[@"beat", @"half", @"half_beat", @"quarter", @"quarter_beat", @"bar", @"section"] containsObject:grid]) {
        return @{@"error": @"grid must be one of: beat, half_beat, quarter_beat, bar, section"};
    }
    if ([buildMode isEqualToString:@"xml"]) buildMode = @"fcpxml";
    if (![@[@"native", @"fcpxml"] containsObject:buildMode]) {
        return @{@"error": @"buildMode must be one of: native, fcpxml"};
    }
    if (targetCurrentTimeline && ![buildMode isEqualToString:@"native"]) {
        return @{@"error": @"targetCurrentTimeline is only supported for native builds"};
    }
    if (segmentMinStep < 1) segmentMinStep = 1;
    if (segmentMaxStep < segmentMinStep) segmentMaxStep = segmentMinStep;

    NSMutableDictionary<NSNumber *, NSNumber *> *stepWeights = [NSMutableDictionary dictionary];
    for (id rawKey in rawStepWeights) {
        NSInteger step = [rawKey integerValue];
        NSInteger weight = [rawStepWeights[rawKey] integerValue];
        if (step < segmentMinStep || step > segmentMaxStep || weight <= 0) continue;
        stepWeights[@(step)] = @(weight);
    }

    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            id timeline = SpliceKit_getActiveTimelineModule();
            if (!timeline) { result = @{@"error": @"No active timeline module"}; return; }

            id sequence = [timeline respondsToSelector:@selector(sequence)]
                ? ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence)) : nil;
            if (!sequence) { result = @{@"error": @"No sequence in timeline"}; return; }

            id primaryObj = [sequence respondsToSelector:@selector(primaryObject)]
                ? ((id (*)(id, SEL))objc_msgSend)(sequence, @selector(primaryObject)) : nil;
            if (!primaryObj) { result = @{@"error": @"Cannot access primary storyline"}; return; }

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
                    result = @{@"error": sourceContext[@"error"]};
                    return;
                }
                sourceVisibleEntries = sourceContext[@"visibleEntries"];
                sourcePrimaryObj = sourceContext[@"primaryObject"];
                if (sourceVisibleEntries.count == 0) {
                    result = @{@"error": [NSString stringWithFormat:@"No visible clips found in sourceProjectName \"%@\"", sourceProjectName]};
                    return;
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
                    result = @{@"error": [NSString stringWithFormat:@"Source handle not found: %@", sourceHandle]};
                    return;
                }
                sourceKey = SpliceKit_handlePointerKey(sourceObj);
                for (NSDictionary *entry in sourceVisibleEntries) {
                    if ([entry[@"pointerKey"] isEqualToString:sourceKey]) {
                        sourceEntry = entry;
                        break;
                    }
                }
                if (!sourceEntry) {
                    result = @{@"error": sourceProjectName.length > 0
                        ? @"Source clip handle is not visible in the requested source project"
                        : @"Source clip is not visible in the active timeline"};
                    return;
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
                    result = @{@"error": sourceProjectName.length > 0
                        ? [NSString stringWithFormat:@"No beat-detected audio clip found in sourceProjectName \"%@\"", sourceProjectName]
                        : @"No beat-detected audio clip found in the active timeline. Select one or pass sourceHandle."};
                    return;
                }
                sourceKey = sourceEntry[@"pointerKey"];
            }

            id sourceItem = sourceEntry[@"item"];
            if (!SpliceKit_boolForSelector(sourceItem, @"hasTimingMetadata")) {
                result = @{@"error": @"Source clip does not have Apple timing metadata. Run beat detection on it first."};
                return;
            }
            SpliceKit_CMTimeRange sourceClipRange = SpliceKit_clipRangeForItem(sourceItem);

            double sourceStartSec = 0.0;
            double sourceEndSec = 0.0;
            double tempo = 0.0;
            NSArray<NSNumber *> *timelineGrid = SpliceKit_translateTimingMetadataToTimeline(
                sourceItem, sourcePrimaryObj, grid, &sourceStartSec, &sourceEndSec, &tempo);
            double sourceDuration = sourceEndSec - sourceStartSec;
            if (timelineGrid.count == 0 || sourceDuration <= 0.0001) {
                result = @{@"error": @"Source clip has no usable timing metadata for the requested grid"};
                return;
            }
            SpliceKit_BrowserClipLookup browserLookup = {0};
            NSString *sourceMediaURL = SpliceKit_assemblyMediaURLForClip(&browserLookup, sourceItem, NULL);
            if (sourceMediaURL.length == 0 && [sourceItem respondsToSelector:NSSelectorFromString(@"media")]) {
                id sourceMedia = ((id (*)(id, SEL))objc_msgSend)(sourceItem, NSSelectorFromString(@"media"));
                SEL originalMediaURLSel = NSSelectorFromString(@"originalMediaURL");
                if (sourceMedia && [sourceMedia respondsToSelector:originalMediaURLSel]) {
                    id originalMediaURL = ((id (*)(id, SEL))objc_msgSend)(sourceMedia, originalMediaURLSel);
                    if ([originalMediaURL respondsToSelector:@selector(absoluteString)]) {
                        sourceMediaURL = ((id (*)(id, SEL))objc_msgSend)(originalMediaURL, @selector(absoluteString)) ?: @"";
                    }
                }
            }
            NSString *sourceFallbackName = [sourceEntry[@"name"] isKindOfClass:[NSString class]]
                ? sourceEntry[@"name"] : SpliceKit_displayNameForItem(sourceItem);
            id sourceBrowserClip = SpliceKit_findBrowserClipMatchingMediaURL(&browserLookup, sourceMediaURL, sourceFallbackName);
            id sourceInsertObject = sourceBrowserClip ?: sourceItem;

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
                result = @{@"error": @"Not enough beat boundaries found inside the source clip"};
                return;
            }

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
                    result = @{@"error": clipSourceContext[@"error"]};
                    return;
                }

                NSArray<NSDictionary *> *clipEntries = clipSourceContext[@"visibleEntries"];
                if (clipEntries.count == 0) {
                    result = @{@"error": [NSString stringWithFormat:@"No visible clips found in clipSourceProjectName \"%@\"", clipSourceProjectName]};
                    return;
                }

                for (NSDictionary *entry in clipEntries) {
                    id clip = entry[@"item"];
                    NSString *pointerKey = entry[@"pointerKey"];
                    if (pointerKey.length == 0) continue;
                    if (requestedClipKeys.count > 0 && ![requestedClipKeys containsObject:pointerKey]) continue;
                    if (![entry[@"hasVideo"] boolValue] || [entry[@"isAudioOnly"] boolValue]) continue;

                    double durationSec = [entry[@"end"] doubleValue] - [entry[@"start"] doubleValue];
                    if (durationSec <= 0.050) continue;

                    NSString *mediaURL = SpliceKit_assemblyMediaURLForClip(&browserLookup, clip, NULL);
                    if (mediaURL.length > 0) {
                        if (sourceMediaURL.length > 0 && [mediaURL isEqualToString:sourceMediaURL]) continue;
                        if (SpliceKit_mediaURLLooksAudioOnly(mediaURL)) continue;
                    }

                    // Resolve the timeline clip to its browser equivalent for native insertion.
                    // The native edit path requires organizer-backed items, not raw
                    // FFAnchoredMediaComponent objects from another sequence's timeline.
                    NSString *clipDisplayName = [entry[@"name"] isKindOfClass:[NSString class]]
                        ? entry[@"name"] : SpliceKit_displayNameForItem(clip);
                    id browserClip = SpliceKit_findBrowserClipMatchingMediaURL(&browserLookup, mediaURL, clipDisplayName);
                    if (!browserClip && mediaURL.length > 0) {
                        // URL didn't match — media is likely inside a browser sequence.
                        // Fall back to name-based matching against browser clips.
                        browserClip = SpliceKit_findBrowserClipMatchingMediaURL(&browserLookup, nil, clipDisplayName);
                    }
                    id poolClip = browserClip ?: clip;
                    double poolDurationSec = durationSec;
                    if (browserClip && [browserClip respondsToSelector:@selector(duration)]) {
                        SpliceKit_CMTime bDur = ((SpliceKit_CMTime (*)(id, SEL))STRET_MSG)(browserClip, @selector(duration));
                        double bDurSec = SpliceKit_cmtimeToSeconds(bDur);
                        if (bDurSec > poolDurationSec) poolDurationSec = bDurSec;
                    }

                    NSString *handle = SpliceKit_storeHandle(poolClip);
                    [clipPool addObject:[NSMutableDictionary dictionaryWithDictionary:@{
                        @"clip": poolClip,
                        @"pointerKey": pointerKey,
                        @"handle": handle ?: @"",
                        @"name": clipDisplayName,
                        @"event": clipSourceProjectName ?: @"",
                        @"durationSeconds": @(poolDurationSec),
                        @"mediaURL": mediaURL ?: @"",
                    }]];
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

                        NSString *mediaURL = SpliceKit_assemblyMediaURLForClip(&browserLookup, clip, NULL);
                        NSString *clipClassName = NSStringFromClass([clip class]) ?: @"";
                        if (mediaURL.length > 0) {
                            if (sourceMediaURL.length > 0 && [mediaURL isEqualToString:sourceMediaURL]) continue;
                            if (SpliceKit_mediaURLLooksAudioOnly(mediaURL)) continue;
                        } else if (hasContainedItems ||
                                   [clipClassName containsString:@"Sequence"] ||
                                   [clipClassName containsString:@"Project"]) {
                            // Keep the song-cut pool on media-backed clips instead of previously generated projects.
                            continue;
                        }

                        NSString *handle = SpliceKit_storeHandle(clip);
                        [clipPool addObject:[NSMutableDictionary dictionaryWithDictionary:@{
                            @"clip": clip,
                            @"pointerKey": pointerKey,
                            @"handle": handle ?: @"",
                            @"name": SpliceKit_displayNameForItem(clip),
                            @"event": browserEventName ?: @"",
                            @"durationSeconds": @(durationSec),
                            @"mediaURL": mediaURL ?: @"",
                        }]];
                    }
                }
            }
            if (clipPool.count == 0) {
                result = @{@"error": clipSourceProjectName.length > 0
                    ? @"No eligible source clips found in the requested clipSourceProjectName"
                    : @"No browser clips found for random beat assembly"};
                return;
            }
            if (includeAudio && !sourceInsertObject && !dryRun) {
                result = @{@"error": @"Couldn't resolve the selected beat source song for native insertion"};
                return;
            }

            NSMutableArray<NSMutableDictionary *> *plan = [NSMutableArray array];
            NSMutableSet<NSString *> *usedClipKeys = [NSMutableSet set];
            NSUInteger assignedClipCount = 0;
            NSUInteger gapCount = 0;
            uint64_t rngState = (uint64_t)randomSeed;
            BOOL isHalfBeatGrid = [grid isEqualToString:@"half_beat"] || [grid isEqualToString:@"half"];
            BOOL forceNextHalfBeat = NO;
            for (NSUInteger boundaryIndex = 0; boundaryIndex + 1 < sortedBoundaries.count;) {
                NSInteger requestedStep;
                if (forceNextHalfBeat) {
                    // Second half of a half-beat pair — force step=1 so the pair
                    // resolves on a whole-beat boundary.
                    requestedStep = 1;
                    forceNextHalfBeat = NO;
                } else {
                    requestedStep = SpliceKit_chooseRandomAssemblyStep(segmentMinStep, segmentMaxStep, stepWeights, &rngState);
                    if (requestedStep == 1 && isHalfBeatGrid && segmentMaxStep > 1) {
                        // Half-beats always come in pairs.
                        forceNextHalfBeat = YES;
                    }
                }
                NSUInteger maxRemaining = sortedBoundaries.count - 1 - boundaryIndex;
                if ((NSUInteger)requestedStep > maxRemaining) requestedStep = (NSInteger)maxRemaining;

                double startSec = [sortedBoundaries[boundaryIndex] doubleValue];
                NSMutableArray<NSMutableDictionary *> *eligible = nil;
                double segmentDuration = 0.0;
                double endSec = startSec;
                NSUInteger nextBoundaryIndex = NSNotFound;

                for (NSInteger step = requestedStep; step >= 1; step--) {
                    NSUInteger candidateNextIndex = MIN(sortedBoundaries.count - 1, boundaryIndex + (NSUInteger)step);
                    if (candidateNextIndex <= boundaryIndex) continue;

                    double candidateEndSec = [sortedBoundaries[candidateNextIndex] doubleValue];
                    double candidateDuration = candidateEndSec - startSec;
                    if (candidateDuration <= 0.0001) continue;

                    NSMutableArray<NSMutableDictionary *> *candidates = [NSMutableArray array];
                    for (NSMutableDictionary *candidate in clipPool) {
                        if (!allowClipReuse && [usedClipKeys containsObject:candidate[@"pointerKey"]]) continue;
                        if ([candidate[@"durationSeconds"] doubleValue] + 0.0001 < candidateDuration) continue;
                        [candidates addObject:candidate];
                    }
                    if (candidates.count > 0) {
                        eligible = candidates;
                        segmentDuration = candidateDuration;
                        endSec = candidateEndSec;
                        nextBoundaryIndex = candidateNextIndex;
                        requestedStep = step;
                        break;
                    }
                }

                if (!eligible || nextBoundaryIndex == NSNotFound) {
                    NSUInteger fallbackNextIndex = MIN(sortedBoundaries.count - 1, boundaryIndex + 1);
                    if (fallbackNextIndex <= boundaryIndex) break;

                    gapCount++;
                    [plan addObject:[NSMutableDictionary dictionaryWithDictionary:@{
                        @"segmentIndex": @(plan.count),
                        @"timelineStartSeconds": @(startSec),
                        @"durationSeconds": @([sortedBoundaries[fallbackNextIndex] doubleValue] - startSec),
                        @"clipName": [NSString stringWithFormat:@"Gap %lu", (unsigned long)(plan.count + 1)],
                        @"status": @"gap",
                    }]];
                    boundaryIndex = fallbackNextIndex;
                    if (maxSegments > 0 && (NSInteger)plan.count >= maxSegments) break;
                    continue;
                }

                NSMutableDictionary *chosen = nil;
                while (eligible.count > 0) {
                    NSUInteger choiceIndex = (NSUInteger)(SpliceKit_nextRandom(&rngState) % (uint64_t)eligible.count);
                    NSMutableDictionary *candidate = eligible[choiceIndex];
                    NSString *mediaURL = candidate[@"mediaURL"];
                    if (![mediaURL isKindOfClass:[NSString class]] || mediaURL.length == 0) {
                        NSString *resolved = SpliceKit_assemblyMediaURLForClip(&browserLookup, candidate[@"clip"], NULL);
                        if (resolved.length > 0) {
                            if (sourceMediaURL.length > 0 && [resolved isEqualToString:sourceMediaURL]) {
                                [eligible removeObjectAtIndex:choiceIndex];
                                continue;
                            }
                            if (SpliceKit_mediaURLLooksAudioOnly(resolved)) {
                                [eligible removeObjectAtIndex:choiceIndex];
                                continue;
                            }
                            candidate[@"mediaURL"] = resolved;
                            mediaURL = resolved;
                        }
                    }

                    if ([buildMode isEqualToString:@"fcpxml"] && mediaURL.length == 0) {
                        [eligible removeObjectAtIndex:choiceIndex];
                        continue;
                    }

                    chosen = candidate;
                    break;
                }

                if (!chosen) {
                    gapCount++;
                    [plan addObject:[NSMutableDictionary dictionaryWithDictionary:@{
                        @"segmentIndex": @(plan.count),
                        @"timelineStartSeconds": @(startSec),
                        @"durationSeconds": @(segmentDuration),
                        @"clipName": [NSString stringWithFormat:@"Gap %lu", (unsigned long)(plan.count + 1)],
                        @"status": @"gap",
                    }]];
                    boundaryIndex = nextBoundaryIndex;
                    if (maxSegments > 0 && (NSInteger)plan.count >= maxSegments) break;
                    continue;
                }

                if (!allowClipReuse) {
                    [usedClipKeys addObject:chosen[@"pointerKey"]];
                }

                double clipDuration = [chosen[@"durationSeconds"] doubleValue];
                double maxIn = MAX(0.0, clipDuration - segmentDuration);
                double inPoint = 0.0;
                if (maxIn > 0.0001) {
                    double unit = (double)(SpliceKit_nextRandom(&rngState) % 1000000ULL) / 1000000.0;
                    inPoint = unit * maxIn;
                }

                assignedClipCount++;
                [plan addObject:[NSMutableDictionary dictionaryWithDictionary:@{
                    @"segmentIndex": @(plan.count),
                    @"timelineStartSeconds": @(startSec),
                    @"durationSeconds": @(segmentDuration),
                    @"clipHandle": chosen[@"handle"] ?: @"",
                    @"clipName": chosen[@"name"] ?: @"Clip",
                    @"clipEvent": chosen[@"event"] ?: @"",
                    @"inSeconds": @(inPoint),
                    @"outSeconds": @(inPoint + segmentDuration),
                    @"mediaURL": chosen[@"mediaURL"] ?: @"",
                    @"step": @(requestedStep),
                    @"status": @"planned",
                }]];
                boundaryIndex = nextBoundaryIndex;
                if (maxSegments > 0 && (NSInteger)plan.count >= maxSegments) break;
            }

            if (plan.count == 0) {
                result = @{@"error": @"Unable to derive any assembly segments from the beat map"};
                return;
            }
            if (gapCount > 0) {
                result = @{@"error": @"Could not cover the full song length with the current clip pool at the requested pacing. Use shorter spans or provide longer video clips."};
                return;
            }

            NSString *destinationProjectName = targetCurrentTimeline
                ? (SpliceKit_displayNameForItem(sequence).length > 0 ? SpliceKit_displayNameForItem(sequence) : projectName)
                : projectName;

            if (dryRun) {
                result = @{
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
                return;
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
                    result = @{@"error": @"Couldn't find a target event for project creation"};
                    return;
                }
                targetEventName = SpliceKit_displayNameForItem(targetEvent) ?: @"SpliceKit Tests";
            }
            NSString *songMediaURLForBuild = sourceMediaURL.length > 0
                ? sourceMediaURL
                : SpliceKit_assemblyMediaURLForClip(&browserLookup, sourceInsertObject, NULL);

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
                    result = @{@"error": fcpxmlError ?: @"Failed to build the song-cut FCPXML document"};
                    return;
                }

                NSDictionary *importResult = SpliceKit_handleFCPXMLImport(@{
                    @"xml": xml,
                    @"internal": @YES,
                }) ?: @{};
                if ([importResult[@"error"] isKindOfClass:[NSString class]]) {
                    result = @{@"error": importResult[@"error"]};
                    return;
                }

                result = @{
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
                return;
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
                    result = @{@"error": @"targetCurrentTimeline requires the active timeline to be empty before assembly"};
                    return;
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
                        SpliceKit_resolveHandle(entry[@"clipHandle"]), &browserLookup);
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
                    result = @{@"error": [NSString stringWithFormat:@"Could not add the segments to \"%@\": %@",
                                          destinationProjectName, appendError]};
                    return;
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
                    SpliceKit_normalizeSourceObjectForInsertion(sourceInsertObject, &browserLookup), songInsertRange);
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

            result = @{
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
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });

    return result ?: @{@"error": @"Failed to assemble random clips to song beats"};
}
