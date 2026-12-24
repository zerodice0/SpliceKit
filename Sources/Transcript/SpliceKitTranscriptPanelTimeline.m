//
//  SpliceKitTranscriptPanelTimeline.m
//  Collects source clips and their time ranges from the timeline and dispatches transcription to the selected engine.
//

#import "SpliceKitTranscriptPanelInternal.h"

@implementation SpliceKitTranscriptPanel (Timeline)

#pragma mark - Transcribe Timeline
//
// Main entry point for transcription. Walks the primary storyline plus any
// anchored (connected) clips, extracts the source media URL, and feeds it to
// the selected engine. All clips are processed in a single batch so the model
// only loads once.
//
- (void)transcribeTimeline {
    SpliceKit_log(@"[Transcript] Starting timeline transcription");

    dispatch_async(dispatch_get_main_queue(), ^{
        self.status = SpliceKitTranscriptStatusTranscribing;
        self.errorMessage = nil;
        [self updateStatusUI:@"Analyzing timeline..."];
        self.spinner.hidden = NO;
        [self.spinner startAnimation:nil];
        self.progressBar.hidden = NO;
        self.progressBar.indeterminate = YES;
        [self.progressBar startAnimation:nil];
        self.refreshButton.enabled = NO;
        self.deleteSilencesButton.enabled = NO;
    });

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        if (self.engine == SpliceKitTranscriptEngineFCPNative || self.engine == SpliceKitTranscriptEngineParakeet) {
            // FCP Native and Parakeet don't need Apple speech authorization
            [self performTimelineTranscription];
        } else {
            [self requestSpeechAuthorizationWithCompletion:^(BOOL authorized) {
                if (!authorized) {
                    // Framework not loaded vs. permission denied are different problems
                    Class srClass = objc_getClass("SFSpeechRecognizer");
                    if (!srClass) {
                        [self setErrorState:@"Apple Speech framework not available. "
                                            "Use Parakeet or FCP Native engine instead."];
                    } else {
                        [self setErrorState:@"Apple Speech not authorized. "
                                            "Use Parakeet or FCP Native engine instead."];
                    }
                    return;
                }
                [self performTimelineTranscription];
            }];
        }
    });
}

// Walks the spine (primary storyline) and also pulls in anchoredItems from each
// spine item so connected clips on higher/lower lanes are transcribable.
// Primary storyline timing still advances sequentially, but connected clips use
// absolute positions via effectiveRangeOfObject: so they do not perturb spine time.
- (void)collectClipsFrom:(NSArray *)items
            primaryObject:(id)primaryObject
               atTimeline:(double *)timelinePos
                     into:(NSMutableArray *)clipInfos {
    for (id item in items) {
        NSString *className = NSStringFromClass([item class]);
        double itemTimelineStart = *timelinePos;

        double clipDuration = 0;
        if ([item respondsToSelector:@selector(duration)]) {
            SpliceKitTranscript_CMTime d = ((SpliceKitTranscript_CMTime (*)(id, SEL))STRET_MSG)(item, @selector(duration));
            clipDuration = CMTimeToSeconds(d);
        }

        BOOL isMedia = [className containsString:@"MediaComponent"];
        BOOL isCollection = [className containsString:@"Collection"] || [className containsString:@"AnchoredClip"];
        BOOL isTransition = [className containsString:@"Transition"];

        if (isMedia && clipDuration > 0) {
            [self addTimelineObject:item
                   defaultTimeline:itemTimelineStart
                      primaryObject:primaryObject
                               into:clipInfos];

        } else if (isCollection && clipDuration > 0) {
            [self addTimelineObject:item
                   defaultTimeline:itemTimelineStart
                      primaryObject:primaryObject
                               into:clipInfos];
        }

        for (id anchoredItem in [self anchoredItemsForTimelineItem:item]) {
            [self addTimelineObject:anchoredItem
                   defaultTimeline:itemTimelineStart
                      primaryObject:primaryObject
                               into:clipInfos];
        }

        if (!isTransition) {
            *timelinePos += clipDuration;
        }
    }
}

- (NSArray *)anchoredItemsForTimelineItem:(id)item {
    SEL anchoredSel = NSSelectorFromString(@"anchoredItems");
    if (![item respondsToSelector:anchoredSel]) return @[];

    id anchoredRaw = ((id (*)(id, SEL))objc_msgSend)(item, anchoredSel);
    if ([anchoredRaw isKindOfClass:[NSArray class]]) return anchoredRaw;
    if ([anchoredRaw isKindOfClass:[NSSet class]]) return [(NSSet *)anchoredRaw allObjects];
    return @[];
}

- (BOOL)effectiveRangeForTimelineObject:(id)item
                          primaryObject:(id)primaryObject
                                  start:(double *)startOut
                               duration:(double *)durationOut {
    if (startOut) *startOut = 0;
    if (durationOut) *durationOut = 0;
    if (!item || !primaryObject) return NO;

    SEL erSel = NSSelectorFromString(@"effectiveRangeOfObject:");
    if (![primaryObject respondsToSelector:erSel]) return NO;

    @try {
        SpliceKitTranscript_CMTimeRange range =
            ((SpliceKitTranscript_CMTimeRange (*)(id, SEL, id))STRET_MSG)(primaryObject, erSel, item);
        double start = CMTimeToSeconds(range.start);
        double duration = CMTimeToSeconds(range.duration);
        if (duration <= 0) return NO;
        if (startOut) *startOut = start;
        if (durationOut) *durationOut = duration;
        return YES;
    } @catch (__unused NSException *e) {
        return NO;
    }
}

- (double)anchoredOffsetForTimelineObject:(id)item {
    SEL offsetSel = NSSelectorFromString(@"anchoredOffset");
    if (![item respondsToSelector:offsetSel]) return -1;

    @try {
        SpliceKitTranscript_CMTime offset =
            ((SpliceKitTranscript_CMTime (*)(id, SEL))STRET_MSG)(item, offsetSel);
        return CMTimeToSeconds(offset);
    } @catch (__unused NSException *e) {
        return -1;
    }
}

- (void)addTimelineObject:(id)item
          defaultTimeline:(double)defaultTimelinePos
             primaryObject:(id)primaryObject
                      into:(NSMutableArray *)clipInfos {
    if (!item) return;

    NSString *className = NSStringFromClass([item class]) ?: @"";
    BOOL isMedia = [className containsString:@"MediaComponent"];
    BOOL isCollection = [className containsString:@"Collection"];
    // FFAnchoredClip is an FFAnchoredMediaRef (has media/clipRef directly) — not a
    // container. Treat it as a media clip, not a collection to dig into.
    BOOL isMediaRef = [className containsString:@"AnchoredClip"] || [className containsString:@"MediaRef"];
    if (!isMedia && !isCollection && !isMediaRef) return;

    double clipDuration = 0;
    if ([item respondsToSelector:@selector(duration)]) {
        SpliceKitTranscript_CMTime d = ((SpliceKitTranscript_CMTime (*)(id, SEL))STRET_MSG)(item, @selector(duration));
        clipDuration = CMTimeToSeconds(d);
    }
    if (clipDuration <= 0) return;

    double timelineStart = defaultTimelinePos;
    double effectiveDuration = clipDuration;
    if (![self effectiveRangeForTimelineObject:item
                                  primaryObject:primaryObject
                                          start:&timelineStart
                                       duration:&effectiveDuration]) {
        double anchoredOffset = [self anchoredOffsetForTimelineObject:item];
        if (anchoredOffset >= 0) timelineStart = anchoredOffset;
    }

    if (isMedia || isMediaRef) {
        [self addMediaClip:item
              timelineObject:item
                   duration:effectiveDuration
                 atTimeline:timelineStart
                       into:clipInfos];
        return;
    }

    SpliceKit_log(@"[Transcript] Collection: %@ (%.2fs) at %.2fs", className, effectiveDuration, timelineStart);

    id innerMedia = [self findFirstMediaInContainer:item];
    if (!innerMedia) return;

    double collTrimStart = 0;
    SEL crSel = NSSelectorFromString(@"clippedRange");
    if ([item respondsToSelector:crSel]) {
        NSMethodSignature *sig = [item methodSignatureForSelector:crSel];
        if (sig && [sig methodReturnLength] == sizeof(SpliceKitTranscript_CMTimeRange)) {
            SpliceKitTranscript_CMTimeRange range;
            NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
            [inv setTarget:item];
            [inv setSelector:crSel];
            [inv invoke];
            [inv getReturnValue:&range];
            collTrimStart = CMTimeToSeconds(range.start);
            SpliceKit_log(@"[Transcript]   collection clippedRange: start=%.2fs dur=%.2fs",
                          collTrimStart, CMTimeToSeconds(range.duration));
        }
    }

    [self addMediaClip:innerMedia
          timelineObject:item
               duration:effectiveDuration
              trimStart:collTrimStart
             atTimeline:timelineStart
                   into:clipInfos];
}

- (id)findFirstMediaInContainer:(id)container {
    id subItems = nil;
    if ([container respondsToSelector:@selector(containedItems)]) {
        subItems = ((id (*)(id, SEL))objc_msgSend)(container, @selector(containedItems));
    }
    if ((!subItems || ![subItems isKindOfClass:[NSArray class]] || [(NSArray *)subItems count] == 0) &&
        [container respondsToSelector:@selector(primaryObject)]) {
        id primary = ((id (*)(id, SEL))objc_msgSend)(container, @selector(primaryObject));
        if (primary && [primary respondsToSelector:@selector(containedItems)]) {
            subItems = ((id (*)(id, SEL))objc_msgSend)(primary, @selector(containedItems));
        }
    }
    if (!subItems || ![subItems isKindOfClass:[NSArray class]]) return nil;

    for (id sub in (NSArray *)subItems) {
        NSString *cls = NSStringFromClass([sub class]);
        if ([cls containsString:@"MediaComponent"]) return sub;
        if ([cls containsString:@"Collection"] || [cls containsString:@"AnchoredClip"]) {
            id found = [self findFirstMediaInContainer:sub];
            if (found) return found;
        }
    }
    return nil;
}

- (void)addMediaClip:(id)clip duration:(double)clipDuration atTimeline:(double)timelinePos into:(NSMutableArray *)clipInfos {
    [self addMediaClip:clip timelineObject:clip duration:clipDuration atTimeline:timelinePos into:clipInfos];
}

- (void)addMediaClip:(id)clip timelineObject:(id)timelineObject duration:(double)clipDuration atTimeline:(double)timelinePos into:(NSMutableArray *)clipInfos {
    double trimStart = 0;
    SEL unclippedSel = NSSelectorFromString(@"unclippedRange");
    if ([clip respondsToSelector:unclippedSel]) {
        NSMethodSignature *sig = [clip methodSignatureForSelector:unclippedSel];
        if (sig && [sig methodReturnLength] == sizeof(SpliceKitTranscript_CMTimeRange)) {
            SpliceKitTranscript_CMTimeRange range;
            NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
            [inv setTarget:clip];
            [inv setSelector:unclippedSel];
            [inv invoke];
            [inv getReturnValue:&range];
            trimStart = CMTimeToSeconds(range.start);
        }
    }
    [self addMediaClip:clip
          timelineObject:timelineObject
               duration:clipDuration
              trimStart:trimStart
             atTimeline:timelinePos
                   into:clipInfos];
}

- (void)addMediaClip:(id)clip duration:(double)clipDuration trimStart:(double)trimStart
          atTimeline:(double)timelinePos into:(NSMutableArray *)clipInfos {
    [self addMediaClip:clip
          timelineObject:clip
               duration:clipDuration
              trimStart:trimStart
             atTimeline:timelinePos
                   into:clipInfos];
}

- (void)addMediaClip:(id)clip timelineObject:(id)timelineObject duration:(double)clipDuration trimStart:(double)trimStart
          atTimeline:(double)timelinePos into:(NSMutableArray *)clipInfos {
    NSMutableDictionary *info = [NSMutableDictionary dictionary];
    info[@"timelineStart"] = @(timelinePos);
    info[@"duration"] = @(clipDuration);
    info[@"handle"] = SpliceKit_storeHandle(clip);
    info[@"className"] = NSStringFromClass([clip class]);
    info[@"trimStart"] = @(trimStart);
    if (timelineObject) info[@"timelineObject"] = timelineObject;
    if (clip) info[@"mediaObject"] = clip;

    // Get the media's timecode origin (unclippedRange.start) for coordinate conversion.
    // FCP stores times in the source media's timecode space, but external ASR tools
    // like Parakeet return file-relative timestamps starting from 0.
    double mediaOrigin = 0;
    SEL ucSel = NSSelectorFromString(@"unclippedRange");
    if ([clip respondsToSelector:ucSel]) {
        NSMethodSignature *sig = [clip methodSignatureForSelector:ucSel];
        if (sig && [sig methodReturnLength] == sizeof(SpliceKitTranscript_CMTimeRange)) {
            SpliceKitTranscript_CMTimeRange range;
            NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
            [inv setTarget:clip];
            [inv setSelector:ucSel];
            [inv invoke];
            [inv getReturnValue:&range];
            mediaOrigin = CMTimeToSeconds(range.start);
        }
    }
    info[@"mediaOrigin"] = @(mediaOrigin);

    if ([clip respondsToSelector:@selector(displayName)]) {
        id name = ((id (*)(id, SEL))objc_msgSend)(clip, @selector(displayName));
        info[@"name"] = name ?: @"Untitled";
    }

    NSURL *mediaURL = [self getMediaURLForClip:clip];
    if (mediaURL) {
        info[@"mediaURL"] = mediaURL;
    }

    SpliceKit_log(@"[Transcript] Clip at %.2fs (dur=%.2fs, trim=%.2fs, mediaOrigin=%.2fs): %@ -> %@",
                  timelinePos, clipDuration, trimStart, mediaOrigin, info[@"name"],
                  mediaURL ? [mediaURL path] : @"(no URL)");

    [clipInfos addObject:info];
}

- (NSArray *)collectClipInfosForSequence:(id)sequence primaryObject:(id)primaryObject errorMessage:(NSString **)errorMessageOut {
    if (errorMessageOut) *errorMessageOut = nil;
    if (!sequence) {
        if (errorMessageOut) *errorMessageOut = @"No sequence in timeline.";
        return nil;
    }
    if (!primaryObject) {
        if (errorMessageOut) *errorMessageOut = @"No primary object in sequence.";
        return nil;
    }

    id items = nil;
    if ([primaryObject respondsToSelector:@selector(containedItems)]) {
        items = ((id (*)(id, SEL))objc_msgSend)(primaryObject, @selector(containedItems));
    }
    if (!items || ![items isKindOfClass:[NSArray class]]) {
        if (errorMessageOut) *errorMessageOut = @"No items on timeline.";
        return nil;
    }

    NSMutableArray *clipInfos = [NSMutableArray array];
    double timelinePos = 0;
    [self collectClipsFrom:(NSArray *)items primaryObject:primaryObject atTimeline:&timelinePos into:clipInfos];
    return [clipInfos copy];
}

- (void)performTimelineTranscription {
    if (self.engine == SpliceKitTranscriptEngineFCPNative) {
        [self performFCPNativeTranscription];
    } else if (self.engine == SpliceKitTranscriptEngineParakeet) {
        [self performParakeetTranscription];
    } else {
        [self performAppleSpeechTranscription];
    }
}

- (id)transcriptAssetCandidateForClipInfo:(NSDictionary *)clipInfo assetsSelector:(SEL)assetsSel {
    id candidate = clipInfo[@"timelineObject"] ?: clipInfo[@"mediaObject"];
    if (![candidate respondsToSelector:assetsSel]) {
        candidate = clipInfo[@"mediaObject"];
    }
    return [candidate respondsToSelector:assetsSel] ? candidate : nil;
}

- (NSString *)mediaPathForTranscriptAsset:(id)asset {
    if (!asset) return nil;

    NSArray<NSString *> *pathsToTry = @[
        @"resolvedURL",
        @"originalMediaURL",
        @"URL",
        @"assetMediaReference.resolvedURL",
        @"media.originalMediaURL",
        @"originalMediaRep.URL",
    ];

    for (NSString *keyPath in pathsToTry) {
        @try {
            id value = [asset valueForKeyPath:keyPath];
            if ([value isKindOfClass:[NSURL class]]) {
                return [(NSURL *)value path];
            }
        } @catch (__unused NSException *e) {
        }
    }

    return nil;
}

@end
