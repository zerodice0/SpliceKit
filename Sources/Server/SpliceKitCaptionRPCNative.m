//
//  SpliceKitCaptionRPCNative.m
//  Generates and verifies native anchored captions in the timeline.
//

#import "SpliceKitServerInternal.h"

#pragma mark - Native Captions (FFAnchoredCaption)
NSDictionary *SpliceKit_handleNativeCaptionsGenerate(NSDictionary *params) {
    NSString *grouping = SpliceKit_jsonString(params[@"grouping"]);
    NSString *language = SpliceKit_jsonString(params[@"language"]);
    NSString *format = SpliceKit_jsonString(params[@"format"]);
    if ((params[@"grouping"] && !grouping) || (params[@"language"] && !language) || (params[@"format"] && !format))
        return @{@"error": @"grouping, language and format must be strings"};
    NSNumber *maxWords = SpliceKit_jsonNumber(params[@"maxWords"]);
    NSNumber *maxSeconds = SpliceKit_jsonNumber(params[@"maxSeconds"]);
    if ((params[@"maxWords"] && (!maxWords || maxWords.doubleValue < 0 ||
            maxWords.doubleValue >= (double)NSUIntegerMax || trunc(maxWords.doubleValue) != maxWords.doubleValue)) ||
        (params[@"maxSeconds"] && !maxSeconds)) return @{@"error": @"Invalid caption grouping limits"};

    SpliceKitCaptionGrouping mode = SpliceKitCaptionGroupingByWordCount;
    NSUInteger words = 1;
    double seconds = 0;
    if ([grouping isEqualToString:@"phrase"] || [grouping isEqualToString:@"sentence"]) {
        mode = SpliceKitCaptionGroupingBySentence;
    } else if ([grouping hasPrefix:@"group:"]) {
        words = (NSUInteger)MAX([[grouping substringFromIndex:6] integerValue], 1);
    } else if ([grouping hasPrefix:@"time:"]) {
        mode = SpliceKitCaptionGroupingByTime;
        seconds = [[grouping substringFromIndex:5] doubleValue];
        if (!isfinite(seconds)) return @{@"error": @"Invalid caption time grouping"};
        seconds = MAX(seconds, 0.1);
    } else if ([grouping isEqualToString:@"social"]) {
        mode = SpliceKitCaptionGroupingSocial;
    }
    if (maxWords) words = MAX(maxWords.unsignedIntegerValue, 1);
    if (maxSeconds) seconds = MAX(maxSeconds.doubleValue, 0.1);

    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        SpliceKitCaptionPanel *panel = [SpliceKitCaptionPanel sharedPanel];
        if (panel.status == SpliceKitCaptionStatusTranscribing || panel.status == SpliceKitCaptionStatusGenerating) {
            result = @{@"error": @"Caption work is already in progress"};
            return;
        }
        panel.groupingMode = mode;
        if (maxWords || mode == SpliceKitCaptionGroupingByWordCount) panel.maxWordsPerSegment = words;
        if (seconds > 0) panel.maxSecondsPerSegment = seconds;
        result = [panel generateNativeCaptions:language format:format];
    });
    return result ?: @{@"error": @"Final Cut Pro did not start caption generation"};
}

NSDictionary *SpliceKit_handleNativeCaptionsVerify(NSDictionary *params) {
    __block NSDictionary *result = nil;

    SpliceKit_executeOnMainThread(^{
        @try {
            id timelineModule = SpliceKit_getActiveTimelineModule();
            if (!timelineModule) {
                result = @{@"error": @"No active timeline module"};
                return;
            }
            id sequence = ((id (*)(id, SEL))objc_msgSend)(timelineModule,
                NSSelectorFromString(@"sequence"));
            if (!sequence) {
                result = @{@"error": @"No sequence in timeline"};
                return;
            }

            NSMutableArray<NSDictionary *> *captionInfos = [NSMutableArray array];
            Class captionClass = NSClassFromString(@"FFAnchoredCaption");
            id primaryObject = ((id (*)(id, SEL))objc_msgSend)(sequence, @selector(primaryObject));
            NSArray *items = ((id (*)(id, SEL))objc_msgSend)(primaryObject, @selector(containedItems));
            SEL anchoredSel = @selector(anchoredItems);
            SEL rangeSel = @selector(clippedRangeInContainerSpace:);
            SEL textSel = @selector(text);
            SEL displayNameSel = @selector(displayName);

            for (id item in items) {
                if (![item respondsToSelector:anchoredSel]) continue;
                id anchoredItems = ((id (*)(id, SEL))objc_msgSend)(item, anchoredSel);
                for (id caption in anchoredItems) {
                    if (![caption isKindOfClass:captionClass]) continue;

                    @try {
                        NSString *text = [caption respondsToSelector:textSel]
                            ? ((id (*)(id, SEL))objc_msgSend)(caption, textSel) : nil;
                        NSString *name = [caption respondsToSelector:displayNameSel]
                            ? ((id (*)(id, SEL))objc_msgSend)(caption, displayNameSel) : nil;

                        NSMutableDictionary *info = [NSMutableDictionary dictionary];
                        if (text) info[@"text"] = text;
                        if (name) info[@"displayName"] = name;
                        info[@"class"] = NSStringFromClass([caption class]);

                        if ([caption respondsToSelector:rangeSel]) {
                            @try {
                                CMTimeRange range = ((CMTimeRange (*)(id, SEL, id))STRET_MSG)(
                                    caption, rangeSel, primaryObject);
                                if (CMTIME_IS_NUMERIC(range.start)) {
                                    info[@"start"] = @(CMTimeGetSeconds(range.start));
                                }
                                if (CMTIME_IS_NUMERIC(range.duration)) {
                                    info[@"duration"] = @(CMTimeGetSeconds(range.duration));
                                }
                            } @catch (NSException *e) {
                                // Keep captions whose timing cannot be read in the primary storyline.
                            }
                        }

                        [captionInfos addObject:info];
                    } @catch (NSException *e) {
                        // Skip problematic items
                    }
                }
            }

            [captionInfos sortWithOptions:NSSortStable usingComparator:^NSComparisonResult(
                    NSDictionary *left, NSDictionary *right) {
                NSNumber *leftStart = left[@"start"], *rightStart = right[@"start"];
                if (!leftStart) return rightStart ? NSOrderedDescending : NSOrderedSame;
                return rightStart ? [leftStart compare:rightStart] : NSOrderedAscending;
            }];

            result = @{
                @"status": @"ok",
                @"captionCount": @(captionInfos.count),
                @"captions": captionInfos,
            };
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });

    return result ?: @{@"error": @"Verification failed"};
}
