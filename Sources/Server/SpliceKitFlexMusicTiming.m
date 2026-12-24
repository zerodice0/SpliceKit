//
//  SpliceKitFlexMusicTiming.m
//  Reads timing metadata from a fitted FlexMusic song.
//

#import "SpliceKitFlexMusicInternal.h"

// ---------- 3. flexmusic.getTiming ----------
NSDictionary *SpliceKit_handleFlexMusicGetTiming(NSDictionary *params) {
    NSString *songUID = params[@"songUID"];
    NSString *handle = params[@"handle"];
    NSNumber *durationSecondsNum = params[@"durationSeconds"];
    if (!songUID && !handle) return @{@"error": @"songUID or handle parameter required"};
    if (!durationSecondsNum) return @{@"error": @"durationSeconds parameter required"};

    double durationSeconds = [durationSecondsNum doubleValue];

    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            // Resolve song
            id song = nil;
            if (handle) {
                song = SpliceKit_resolveHandle(handle);
            }
            if (!song && songUID) {
                id library = SpliceKit_getFlexMusicLibrary();
                if (library) {
                    SEL forUIDSel = NSSelectorFromString(@"songForUID:");
                    if ([library respondsToSelector:forUIDSel]) {
                        song = ((id (*)(id, SEL, id))objc_msgSend)(library, forUIDSel, songUID);
                    }
                }
            }
            if (!song) {
                result = @{@"error": @"Song not found"};
                return;
            }

            SpliceKit_CMTime durTime = SpliceKit_cmtimeFromSeconds(durationSeconds);

            // Get options for duration - try FFAnchoredFlexMusicObject first
            id options = nil;
            Class ffFlexObj = objc_getClass("FFAnchoredFlexMusicObject");
            if (ffFlexObj) {
                SEL optSel = NSSelectorFromString(@"optionsForDuration:");
                if ([ffFlexObj respondsToSelector:optSel]) {
                    options = ((id (*)(id, SEL, SpliceKit_CMTime))objc_msgSend)(
                        (id)ffFlexObj, optSel, durTime);
                }
            }
            if (!options) {
                // Build options manually
                NSMutableDictionary *opts = [NSMutableDictionary dictionary];
                // Look up option constants via dlsym
                NSString *loopOpt = SpliceKit_flexMusicConstant("FMSong_Option_LoopSongForLongDurations");
                NSString *outroOpt = SpliceKit_flexMusicConstant("FMSong_Option_OutroCanBeShortened");
                if (loopOpt) opts[loopOpt] = @YES;
                if (outroOpt) opts[outroOpt] = @YES;
                options = opts;
            }

            // Get rendition
            id rendition = nil;
            SEL rendSel = NSSelectorFromString(@"renditionForDuration:withOptions:");
            if ([song respondsToSelector:rendSel]) {
                rendition = ((id (*)(id, SEL, SpliceKit_CMTime, id))objc_msgSend)(
                    song, rendSel, durTime, options);
            }
            if (!rendition) {
                // Try simpler renditionForDuration:
                SEL rendSel2 = NSSelectorFromString(@"renditionForDuration:");
                if ([song respondsToSelector:rendSel2]) {
                    rendition = ((id (*)(id, SEL, SpliceKit_CMTime))objc_msgSend)(
                        song, rendSel2, durTime);
                }
            }
            if (!rendition) {
                result = @{@"error": @"Could not get rendition for specified duration"};
                return;
            }

            NSString *rendHandle = SpliceKit_storeHandle(rendition);
            NSMutableDictionary *timing = [NSMutableDictionary dictionary];
            timing[@"renditionHandle"] = rendHandle;
            timing[@"renditionClass"] = NSStringFromClass([rendition class]);

            // Get fitted duration from rendition
            SEL rendDurSel = NSSelectorFromString(@"duration");
            if ([rendition respondsToSelector:rendDurSel]) {
                SpliceKit_CMTime rd = ((SpliceKit_CMTime (*)(id, SEL))STRET_MSG)(rendition, rendDurSel);
                timing[@"fittedDurationSeconds"] = @(SpliceKit_cmtimeToSeconds(rd));
            }

            // Extract timed metadata using identifier constants
            NSString *beatId = SpliceKit_flexMusicConstant("FMTimedMetadataIdentifierBeat");
            NSString *barId = SpliceKit_flexMusicConstant("FMTimedMetadataIdentifierBar");
            NSString *sectionId = SpliceKit_flexMusicConstant("FMTimedMetadataIdentifierSection");
            NSString *segmentId = SpliceKit_flexMusicConstant("FMTimedMetadataIdentifierSegment");
            NSString *onsetId = SpliceKit_flexMusicConstant("FMTimedMetadataIdentifierOnset");

            SEL timedMetaSel = NSSelectorFromString(@"timedMetadataItemsWithIdentifier:");
            BOOL hasTimedMeta = [rendition respondsToSelector:timedMetaSel];

            // Helper block to extract time arrays from timed metadata
            NSArray *(^extractTimes)(NSString *) = ^NSArray *(NSString *identifier) {
                if (!identifier || !hasTimedMeta) return @[];
                id items = ((id (*)(id, SEL, id))objc_msgSend)(rendition, timedMetaSel, identifier);
                if (![items isKindOfClass:[NSArray class]]) return @[];
                NSMutableArray *times = [NSMutableArray array];
                for (id item in (NSArray *)items) {
                    SEL timeSel = NSSelectorFromString(@"time");
                    if ([item respondsToSelector:timeSel]) {
                        SpliceKit_CMTime t = ((SpliceKit_CMTime (*)(id, SEL))STRET_MSG)(item, timeSel);
                        [times addObject:@(SpliceKit_cmtimeToSeconds(t))];
                    }
                }
                return times;
            };

            timing[@"beats"] = extractTimes(beatId);
            timing[@"bars"] = extractTimes(barId);
            timing[@"sections"] = extractTimes(sectionId);
            timing[@"segments"] = extractTimes(segmentId);
            timing[@"onsets"] = extractTimes(onsetId);

            // Also try FFFlexMusicTimingMetadata if direct timed metadata is empty
            if ([timing[@"beats"] count] == 0) {
                Class ffTimingClass = objc_getClass("FFFlexMusicTimingMetadata");
                if (ffTimingClass) {
                    SEL initRendSel = NSSelectorFromString(@"initWithSongRendition:clippedRange:");
                    if ([ffTimingClass instancesRespondToSelector:initRendSel]) {
                        // Full range
                        SpliceKit_CMTime start = {0, 600, 1, 0};
                        SpliceKit_CMTimeRange fullRange = {start, durTime};

                        id tmObj = ((id (*)(id, SEL))objc_msgSend)((id)ffTimingClass, @selector(alloc));
                        tmObj = ((id (*)(id, SEL, id, SpliceKit_CMTimeRange))objc_msgSend)(
                            tmObj, initRendSel, rendition, fullRange);

                        if (tmObj) {
                            SEL newMetaSel = NSSelectorFromString(@"newTimingMetadataForType:");
                            if ([tmObj respondsToSelector:newMetaSel]) {
                                // Type 1 = beats, 2 = bars, 4 = sections
                                int types[] = {1, 2, 4};
                                NSString *keys[] = {@"beats", @"bars", @"sections"};
                                for (int i = 0; i < 3; i++) {
                                    id metaItems = ((id (*)(id, SEL, int))objc_msgSend)(
                                        tmObj, newMetaSel, types[i]);
                                    if ([metaItems isKindOfClass:[NSArray class]]) {
                                        NSMutableArray *times = [NSMutableArray array];
                                        for (id item in (NSArray *)metaItems) {
                                            SEL timeSel2 = NSSelectorFromString(@"time");
                                            if ([item respondsToSelector:timeSel2]) {
                                                SpliceKit_CMTime t = ((SpliceKit_CMTime (*)(id, SEL))STRET_MSG)(item, timeSel2);
                                                [times addObject:@(SpliceKit_cmtimeToSeconds(t))];
                                            }
                                        }
                                        if (times.count > 0) timing[keys[i]] = times;
                                    }
                                }
                            }
                        }
                    }
                }
            }

            // Report available identifiers
            NSMutableArray *availableIds = [NSMutableArray array];
            if (beatId) [availableIds addObject:@"beat"];
            if (barId) [availableIds addObject:@"bar"];
            if (sectionId) [availableIds addObject:@"section"];
            if (segmentId) [availableIds addObject:@"segment"];
            if (onsetId) [availableIds addObject:@"onset"];
            timing[@"availableIdentifiers"] = availableIds;

            result = timing;
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result ?: @{@"error": @"Failed to get timing"};
}
