//
//  SpliceKitAssemblyMedia.m
//  Resolves browser clips, source media and insertion objects.
//

#import "SpliceKitAssemblyInternal.h"

BOOL SpliceKit_mediaURLLooksAudioOnly(NSString *urlString) {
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

NSArray *SpliceKit_copyBrowserClipsForEvent(id event) {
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

NSString *SpliceKit_assemblyMediaURLForClip(SpliceKit_BrowserClipLookup *lookup, id clip, BOOL *timedOut) {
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

id SpliceKit_findBrowserClipMatchingMediaURL(SpliceKit_BrowserClipLookup *lookup,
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

id SpliceKit_normalizeSourceObjectForInsertion(id sourceObject, SpliceKit_BrowserClipLookup *lookup) {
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
