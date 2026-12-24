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
    if (![NSThread isMainThread]) {
        SpliceKit_executeOnMainThread(^{ [self transcribeTimeline]; });
        return;
    }

    NSObject *job = [self beginTranscriptionWithMessage:@"Analyzing timeline..."];
    if (!job) return;

    SpliceKitTranscriptEngine engine = self.engine;
    NSString *model = self.parakeetModelVersion ?: @"v3";
    BOOL speakers = self.speakerDetectionEnabled;
    [self runTranscriptionWorkForJob:job work:^{
        if (engine == SpliceKitTranscriptEngineFCPNative) {
            [self performFCPNativeTranscriptionForJob:job];
        } else if (engine == SpliceKitTranscriptEngineParakeet) {
            [self performParakeetTranscriptionForJob:job model:model speakers:speakers];
        } else {
            [self requestSpeechAuthorizationForJob:job completion:^(BOOL authorized) {
                if (!authorized) {
                    [self failTranscriptionForJob:job error:@"Apple Speech unavailable or not authorized. "
                                                             "Use Parakeet or FCP Native instead."];
                    return;
                }
                [self performAppleSpeechTranscriptionForJob:job speakers:speakers];
            }];
        }
    }];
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

@implementation SpliceKitTranscriptPanel (TranscriptionJobs)

- (NSObject *)beginTranscriptionWithMessage:(NSString *)message {
    if (self.transcriptionJob) return nil;
    NSObject *job = [NSObject new];
    self.transcriptionJob = job;
    @try {
        id sequence = [self currentSequence];
        self.transcriptionSequence = sequence;
        self.transcriptionHadSequence = sequence != nil;
        self.status = SpliceKitTranscriptStatusTranscribing;
        self.errorMessage = nil;
        self.completedTranscriptions = 0;
        self.totalTranscriptions = 0;
        BOOL hadWords = self.mutableWords.count > 0;
        @synchronized (self.mutableWords) {
            [self.mutableWords removeAllObjects];
        }
        [self.mutableSilences removeAllObjects];
        if (hadWords && self.textView) [self rebuildTextView];
        self.fullText = nil;
        [self updateStatusUI:message];
        self.spinner.hidden = NO;
        [self.spinner startAnimation:nil];
        self.progressBar.hidden = NO;
        self.progressBar.indeterminate = YES;
        [self.progressBar startAnimation:nil];
        self.refreshButton.enabled = NO;
        self.deleteSilencesButton.enabled = NO;
        return job;
    } @catch (NSException *e) {
        [self failTranscriptionForJob:job error:e.reason];
        return nil;
    }
}

- (void)runTranscriptionWorkForJob:(NSObject *)job work:(dispatch_block_t)work {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @try {
            work();
        } @catch (NSException *e) {
            [self failTranscriptionForJob:job error:e.reason];
        }
    });
}

- (void)enqueueTranscriptionUpdateForJob:(NSObject *)job update:(dispatch_block_t)update {
    SpliceKit_executeOnMainThreadAsync(^{
        if (self.transcriptionJob != job) return;
        @try {
            update();
        } @catch (NSException *e) {
            [self setErrorState:e.reason ?: e.name];
        }
    });
}

- (void)failTranscriptionForJob:(NSObject *)job error:(NSString *)error {
    [self enqueueTranscriptionUpdateForJob:job update:^{
        [self setErrorState:error ?: @"Transcription failed"];
    }];
}

- (void)finishTranscriptionForJob:(NSObject *)job
                           words:(NSArray<SpliceKitTranscriptWord *> *)words
                      engineName:(NSString *)engineName
                       startTime:(NSDate *)startTime
                       clipCount:(NSUInteger)clipCount {
    [self enqueueTranscriptionUpdateForJob:job update:^{
        id sequence = [self currentSequence];
        if (self.transcriptionSequence != sequence || (self.transcriptionHadSequence && !sequence)) {
            [self setErrorState:@"Project changed during transcription. Open the project and transcribe again."];
            return;
        }
        @synchronized (self.mutableWords) {
            if (words) [self.mutableWords setArray:words];
            [self.mutableWords sortUsingComparator:^NSComparisonResult(SpliceKitTranscriptWord *a, SpliceKitTranscriptWord *b) {
                if (a.startTime < b.startTime) return NSOrderedAscending;
                if (a.startTime > b.startTime) return NSOrderedDescending;
                return NSOrderedSame;
            }];
            for (NSUInteger i = 0; i < self.mutableWords.count; i++) {
                self.mutableWords[i].wordIndex = i;
            }
        }

        [self detectSilences];
        [self assignSpeakers];
        self.status = SpliceKitTranscriptStatusReady;
        [self rebuildTextView];
        [self startPlayheadTimer];
        [self stopTranscriptionProgress];

        NSUInteger wordCount = self.mutableWords.count, silenceCount = self.mutableSilences.count;
        self.deleteSilencesButton.enabled = silenceCount > 0;
        NSString *label = engineName ? [NSString stringWithFormat:@" (%@)", engineName] : @"";
        [self updateStatusUI:[NSString stringWithFormat:@"%lu words, %lu pauses%@",
            (unsigned long)wordCount, (unsigned long)silenceCount, label]];
        if (startTime) {
            SpliceKitTranscriptDiag_logSummary(engineName, -startTime.timeIntervalSinceNow,
                                               wordCount, silenceCount, clipCount, nil);
        }
        [[NSNotificationCenter defaultCenter] postNotificationName:@"SpliceKitTranscriptDidComplete" object:self];
        self.transcriptionJob = nil;
    }];
}

@end
