//
//  SpliceKitCaptionRPCNative.m
//  Generates and verifies native anchored captions in the timeline.
//

#import "SpliceKitServerInternal.h"

#pragma mark - Native Captions (FFAnchoredCaption)
NSDictionary *SpliceKit_handleNativeCaptionsGenerate(NSDictionary *params) {
    SpliceKitCaptionPanel *panel = [SpliceKitCaptionPanel sharedPanel];

    // Apply grouping mode if specified
    NSString *grouping = params[@"grouping"] ?: @"word";
    if ([grouping isEqualToString:@"word"]) {
        panel.groupingMode = SpliceKitCaptionGroupingByWordCount;
        panel.maxWordsPerSegment = 1;
    } else if ([grouping isEqualToString:@"phrase"] || [grouping isEqualToString:@"sentence"]) {
        panel.groupingMode = SpliceKitCaptionGroupingBySentence;
    } else if ([grouping hasPrefix:@"group:"]) {
        NSInteger n = [[grouping substringFromIndex:6] integerValue];
        panel.groupingMode = SpliceKitCaptionGroupingByWordCount;
        panel.maxWordsPerSegment = MAX(n, 1);
    } else if ([grouping hasPrefix:@"time:"]) {
        double s = [[grouping substringFromIndex:5] doubleValue];
        panel.groupingMode = SpliceKitCaptionGroupingByTime;
        panel.maxSecondsPerSegment = MAX(s, 0.1);
    } else if ([grouping isEqualToString:@"social"]) {
        panel.groupingMode = SpliceKitCaptionGroupingSocial;
    } else {
        // Default: word-by-word
        panel.groupingMode = SpliceKitCaptionGroupingByWordCount;
        panel.maxWordsPerSegment = 1;
    }

    // Also accept explicit maxWords / maxSeconds overrides
    if (params[@"maxWords"]) {
        panel.maxWordsPerSegment = MAX([params[@"maxWords"] unsignedIntegerValue], 1);
    }
    if (params[@"maxSeconds"]) {
        panel.maxSecondsPerSegment = MAX([params[@"maxSeconds"] doubleValue], 0.1);
    }

    NSString *language = params[@"language"] ?: @"en";
    NSString *format = params[@"format"] ?: @"ITT";

    return [panel generateNativeCaptions:language format:format];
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
