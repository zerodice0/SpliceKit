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

NSString *SpliceKit_assemblyMediaURLForClip(SpliceKit_BrowserClipLookup *lookup, id clip) {
    NSProcessInfo *clock = NSProcessInfo.processInfo;
    if (clock.systemUptime >= lookup->deadline) lookup->stopped = YES;
    if (lookup->stopped) return nil;
    if (!clip) return @"";

    id cached = [lookup->urlsByClip objectForKey:clip];
    if (cached) return cached == NSNull.null ? nil : cached;

    BOOL timedOut = NO;
    NSString *mediaURL = SpliceKit_getMediaURLForClipWithTimeoutStatus(clip, &timedOut) ?: @"";
    if (clock.systemUptime >= lookup->deadline) lookup->stopped = YES;
    [lookup->urlsByClip setObject:timedOut ? NSNull.null : (id)mediaURL forKey:clip];
    return timedOut || lookup->stopped ? nil : mediaURL;
}

id SpliceKit_findBrowserClipMatchingMediaURL(SpliceKit_BrowserClipLookup *lookup,
                                             NSString *mediaURL, NSString *fallbackName) {
    if (mediaURL.length > 0) {
        id match = lookup->firstClipByURL[mediaURL];
        if (match) return match;
        while (!lookup->stopped && lookup->nextURLIndex < lookup->clips.count) {
            id clip = lookup->clips[lookup->nextURLIndex++][@"clip"];
            NSString *url = SpliceKit_assemblyMediaURLForClip(lookup, clip);
            if (url.length && !lookup->firstClipByURL[url]) lookup->firstClipByURL[url] = clip;
            if ([url isEqualToString:mediaURL]) return clip;
        }
        return nil;
    }
    if (fallbackName.length == 0) return nil;
    for (NSDictionary *entry in lookup->clips) {
        id clip = entry[@"clip"];
        if ([lookup->urlsByClip objectForKey:clip] != NSNull.null &&
            [entry[@"name"] localizedCaseInsensitiveContainsString:fallbackName]) return clip;
    }
    return nil;
}

id SpliceKit_assemblyOrganizerItem(id sourceObject) {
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

    return nil;
}
