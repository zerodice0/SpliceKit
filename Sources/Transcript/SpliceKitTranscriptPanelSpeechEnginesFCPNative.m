//
//  SpliceKitTranscriptPanelSpeechEnginesFCPNative.m
//  Transcribes timeline clips through Final Cut Pro's native speech analyzer.
//

#import "SpliceKitTranscriptPanelInternal.h"

@implementation SpliceKitTranscriptPanel (SpeechEngineFCPNative)

#pragma mark - FCP Native Transcription (AASpeechAnalyzer via FFTranscriptionCoordinator)
- (void)performFCPNativeTranscription {
    SpliceKit_log(@"[Transcript] Using FCP Native engine (FFTranscriptionCoordinator)");
    NSDate *diagStartTime = [NSDate date];

    // Gather assets from timeline clips on the main thread.
    // FCP's own startBackgroundTranscriptionForClips: iterates clips and calls
    // [clip assets] (an NSSet of FFAsset) then unions them all together.
    // We replicate that exact pattern here.
    __block NSArray *assetArray = nil;
    __block NSMapTable *clipInfosByAsset = nil;
    __block NSDictionary<NSString *, NSArray<NSDictionary *> *> *clipInfosByPath = nil;

    SpliceKit_executeOnMainThread(^{
        @try {
            id timeline = [self getActiveTimelineModule];
            if (!timeline) {
                [self setErrorState:@"No active timeline. Open a project first."];
                return;
            }

            // Detect frame rate
            if ([timeline respondsToSelector:@selector(sequenceFrameDuration)]) {
                SpliceKitTranscript_CMTime fd = ((SpliceKitTranscript_CMTime (*)(id, SEL))STRET_MSG)(
                    timeline, @selector(sequenceFrameDuration));
                if (fd.timescale > 0 && fd.value > 0) {
                    self.frameRate = (double)fd.timescale / fd.value;
                }
            }

            id sequence = ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence));
            id primaryObj = [sequence respondsToSelector:@selector(primaryObject)]
                ? ((id (*)(id, SEL))objc_msgSend)(sequence, @selector(primaryObject))
                : nil;

            NSString *collectError = nil;
            NSArray *clipInfos = [self collectClipInfosForSequence:sequence
                                                      primaryObject:primaryObj
                                                       errorMessage:&collectError];
            if (!clipInfos) {
                [self setErrorState:collectError ?: @"No items on timeline."];
                return;
            }
            SpliceKitTranscriptDiag_logClipInfos(clipInfos, @"FCP Native");
            SpliceKitTranscriptDiag_logFCPNativeState(clipInfos);

            // modalTranscriptsForClips expects objects that respond to `assets`
            // (like FFAnchoredObject subclasses). It internally calls [clip assets]
            // to get FFAsset objects. We pass the containedItems directly.
            // Also include the sequence itself as a fallback.
            NSMutableOrderedSet *clipObjects = [NSMutableOrderedSet orderedSet];
            SEL assetsSel = NSSelectorFromString(@"assets");
            clipInfosByAsset = [NSMapTable strongToStrongObjectsMapTable];
            NSMutableDictionary<NSString *, NSMutableArray<NSDictionary *> *> *mutableClipInfosByPath = [NSMutableDictionary dictionary];

            // Track which FFAsset objects we've already seen so we don't send
            // the same source file to modalTranscriptsForClips twice (v1 + a1
            // components share the same FFAsset but are different objects).
            NSMutableSet *seenAssets = [NSMutableSet set];

            for (NSDictionary *clipInfo in clipInfos) {
                NSURL *mediaURL = clipInfo[@"mediaURL"];
                if (mediaURL.path.length > 0) {
                    NSMutableArray *clipsForPath = mutableClipInfosByPath[mediaURL.path];
                    if (!clipsForPath) {
                        clipsForPath = [NSMutableArray array];
                        mutableClipInfosByPath[mediaURL.path] = clipsForPath;
                    }
                    [clipsForPath addObject:clipInfo];
                }

                id candidate = [self transcriptAssetCandidateForClipInfo:clipInfo assetsSelector:assetsSel];
                if (candidate) {
                    id itemAssets = ((id (*)(id, SEL))objc_msgSend)(candidate, assetsSel);
                    if ([itemAssets isKindOfClass:[NSSet class]] && [(NSSet *)itemAssets count] > 0) {
                        // Check if we've already seen these assets (v1/a1 dedup)
                        BOOL allSeen = YES;
                        for (id asset in (NSSet *)itemAssets) {
                            if (![seenAssets containsObject:asset]) {
                                allSeen = NO;
                                break;
                            }
                        }
                        if (allSeen) {
                            SpliceKit_log(@"[Transcript] Dedup: skipping %@ (assets already covered)",
                                NSStringFromClass([candidate class]));
                            // Still add to path mapping for word lookup
                            continue;
                        }

                        [clipObjects addObject:candidate];
                        SpliceKit_log(@"[Transcript] Item %@ has %lu assets",
                            NSStringFromClass([candidate class]), (unsigned long)[(NSSet *)itemAssets count]);

                        // Map by FFAsset objects (what we expect as result keys)
                        for (id asset in (NSSet *)itemAssets) {
                            [seenAssets addObject:asset];
                            NSMutableArray *clipsForAsset = [clipInfosByAsset objectForKey:asset];
                            if (!clipsForAsset) {
                                clipsForAsset = [NSMutableArray array];
                                [clipInfosByAsset setObject:clipsForAsset forKey:asset];
                            }
                            [clipsForAsset addObject:clipInfo];
                        }

                        // Also map by candidate object itself — modalTranscriptsForClips
                        // may return the candidate (e.g. FFAnchoredCollection) as the key
                        // rather than the FFAsset, depending on FCP version.
                        NSMutableArray *clipsForCandidate = [clipInfosByAsset objectForKey:candidate];
                        if (!clipsForCandidate) {
                            clipsForCandidate = [NSMutableArray array];
                            [clipInfosByAsset setObject:clipsForCandidate forKey:candidate];
                        }
                        [clipsForCandidate addObject:clipInfo];
                    }
                }
            }

            // If no items had assets, try the sequence itself
            if (clipObjects.count == 0 && [sequence respondsToSelector:assetsSel]) {
                [clipObjects addObject:sequence];
                SpliceKit_log(@"[Transcript] Using sequence as clip source");
            }

            assetArray = [clipObjects array];
            clipInfosByPath = [mutableClipInfosByPath copy];
            SpliceKit_log(@"[Transcript] Collected %lu clip objects for transcription",
                          (unsigned long)assetArray.count);

        } @catch (NSException *e) {
            [self setErrorState:[NSString stringWithFormat:@"Error reading timeline: %@", e.reason]];
        }
    });

    if (!assetArray || assetArray.count == 0) {
        if (self.status != SpliceKitTranscriptStatusError) {
            [self setErrorState:@"No assets found on timeline. Try Apple Speech engine instead."];
        }
        return;
    }

    SpliceKit_log(@"[Transcript] Found %lu assets for FCP native transcription", (unsigned long)assetArray.count);

    dispatch_async(dispatch_get_main_queue(), ^{
        [self updateStatusUI:[NSString stringWithFormat:@"Transcribing %lu asset(s) via FCP engine...",
            (unsigned long)assetArray.count]];
        self.progressBar.hidden = NO;
        self.progressBar.indeterminate = YES;
        [self.progressBar startAnimation:nil];
    });

    [self.mutableWords removeAllObjects];
    [self.mutableSilences removeAllObjects];

    // Call FFTranscriptionCoordinator.modalTranscriptsForClips:locale:
    // This must run off the main thread (the decompiled code asserts this)
    @try {
        Class coordClass = objc_getClass("FFTranscriptionCoordinator");
        if (!coordClass) {
            [self setErrorState:@"FFTranscriptionCoordinator not found. FCP Native engine unavailable."];
            return;
        }

        // Check if platform supports transcription
        BOOL supported = ((BOOL (*)(id, SEL))objc_msgSend)(coordClass,
            NSSelectorFromString(@"platformSupportsTranscription"));
        if (!supported) {
            [self setErrorState:@"Transcription not supported on this platform. Try Apple Speech engine."];
            return;
        }

        id coordinator = ((id (*)(id, SEL))objc_msgSend)(coordClass,
            NSSelectorFromString(@"sharedCoordinator"));
        if (!coordinator) {
            [self setErrorState:@"Could not get FFTranscriptionCoordinator. Try Apple Speech engine."];
            return;
        }

        // Get the system language or default to en-US
        NSString *locale = [[NSLocale currentLocale] languageCode] ?: @"en";
        NSString *localeID = [[NSLocale currentLocale] localeIdentifier] ?: @"en-US";

        SpliceKit_log(@"[Transcript] Calling modalTranscriptsForClips with %lu assets, locale=%@",
                      (unsigned long)assetArray.count, localeID);

        // modalTranscriptsForClips:locale: — synchronous, must be called off main thread
        // It internally calls [clip assets] on each item, so we pass the assets array
        SEL modalSel = NSSelectorFromString(@"modalTranscriptsForClips:locale:");
        id resultMap = ((id (*)(id, SEL, id, id))objc_msgSend)(coordinator, modalSel, assetArray, localeID);

        if (!resultMap) {
            [self setErrorState:@"FCP transcription returned no results. Try Apple Speech engine."];
            return;
        }

        SpliceKit_log(@"[Transcript] FCP transcription complete, processing results...");

        dispatch_async(dispatch_get_main_queue(), ^{
            [self updateStatusUI:@"Processing transcript..."];
            self.progressBar.indeterminate = NO;
            self.progressBar.doubleValue = 0.5;
        });

        // Extract words from the FFTranscript objects in the result map
        // resultMap is an NSMapTable: FFAsset -> FFTranscript
        NSUInteger totalWords = 0;

        @try {
            // NSMapTable enumeration
            id keyEnumerator = ((id (*)(id, SEL))objc_msgSend)(resultMap,
                NSSelectorFromString(@"keyEnumerator"));

            id asset;
            while ((asset = ((id (*)(id, SEL))objc_msgSend)(keyEnumerator, @selector(nextObject)))) {
                id transcript = ((id (*)(id, SEL, id))objc_msgSend)(resultMap,
                    NSSelectorFromString(@"objectForKey:"), asset);
                if (!transcript) continue;

                NSArray<NSDictionary *> *matchingClipInfos = [clipInfosByAsset objectForKey:asset];

                // FCP may return clip objects (FFAnchoredCollection) as keys, not FFAsset.
                // Try resolving the clip's .assets and matching each one.
                if (matchingClipInfos.count == 0 && [asset respondsToSelector:NSSelectorFromString(@"assets")]) {
                    id innerAssets = ((id (*)(id, SEL))objc_msgSend)(asset, NSSelectorFromString(@"assets"));
                    if ([innerAssets isKindOfClass:[NSSet class]]) {
                        for (id innerAsset in (NSSet *)innerAssets) {
                            matchingClipInfos = [clipInfosByAsset objectForKey:innerAsset];
                            if (matchingClipInfos.count > 0) break;
                        }
                    }
                }

                // Fallback: match by media file path
                if (matchingClipInfos.count == 0) {
                    NSString *assetPath = [self mediaPathForTranscriptAsset:asset];
                    if (assetPath.length > 0) {
                        matchingClipInfos = clipInfosByPath[assetPath];
                    }
                }
                if (matchingClipInfos.count == 0) {
                    SpliceKit_log(@"[Transcript] No clip mapping found for FCP transcript asset %@ — "
                                  "tried direct lookup, .assets lookup, and media path fallback",
                                  NSStringFromClass([asset class]));
                    continue;
                }

                // Get phrases from transcript
                id phrases = ((id (*)(id, SEL))objc_msgSend)(transcript,
                    NSSelectorFromString(@"phrases"));
                if (!phrases || ![phrases isKindOfClass:[NSArray class]]) continue;

                NSMutableArray<NSDictionary *> *assetWords = [NSMutableArray array];

                for (id phrase in (NSArray *)phrases) {
                    // Get words from phrase
                    id phraseWords = ((id (*)(id, SEL))objc_msgSend)(phrase,
                        NSSelectorFromString(@"words"));
                    if (!phraseWords || ![phraseWords isKindOfClass:[NSArray class]]) continue;

                    for (id fcpWord in (NSArray *)phraseWords) {
                        NSString *text = ((id (*)(id, SEL))objc_msgSend)(fcpWord,
                            NSSelectorFromString(@"text"));
                        if (!text || text.length == 0) continue;

                        // Get timeRange (CMTimeRange struct)
                        SEL trSel = NSSelectorFromString(@"timeRange");
                        NSMethodSignature *sig = [fcpWord methodSignatureForSelector:trSel];
                        if (!sig || [sig methodReturnLength] != sizeof(SpliceKitTranscript_CMTimeRange)) continue;

                        SpliceKitTranscript_CMTimeRange timeRange;
                        NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
                        [inv setTarget:fcpWord];
                        [inv setSelector:trSel];
                        [inv invoke];
                        [inv getReturnValue:&timeRange];

                        double startTime = CMTimeToSeconds(timeRange.start);
                        double duration = CMTimeToSeconds(timeRange.duration);

                        if (duration <= 0) continue;
                        [assetWords addObject:@{
                            @"text": text,
                            @"startTime": @(startTime),
                            @"duration": @(duration),
                        }];
                    }
                }

                for (NSDictionary *clipInfo in matchingClipInfos) {
                    double timelineStart = [clipInfo[@"timelineStart"] doubleValue];
                    double trimStart = [clipInfo[@"trimStart"] doubleValue];
                    double clipDuration = [clipInfo[@"duration"] doubleValue];
                    NSString *clipHandle = clipInfo[@"handle"];
                    NSURL *mediaURL = clipInfo[@"mediaURL"];
                    NSString *sourcePath = mediaURL.path ?: [self mediaPathForTranscriptAsset:asset];

                    for (NSDictionary *assetWord in assetWords) {
                        double startTime = [assetWord[@"startTime"] doubleValue];
                        double duration = [assetWord[@"duration"] doubleValue];
                        if (startTime < trimStart || startTime >= trimStart + clipDuration) {
                            continue;
                        }

                        double timelineDuration = MIN(duration, (trimStart + clipDuration) - startTime);
                        if (timelineDuration <= 0) continue;

                        SpliceKitTranscriptWord *word = [[SpliceKitTranscriptWord alloc] init];
                        word.text = assetWord[@"text"] ?: @"";
                        word.startTime = timelineStart + (startTime - trimStart);
                        word.duration = timelineDuration;
                        word.confidence = 1.0; // FCP native doesn't provide per-word confidence
                        word.clipHandle = clipHandle;
                        word.clipTimelineStart = timelineStart;
                        word.sourceMediaOffset = trimStart;
                        word.sourceMediaTime = startTime; // FCP native times are source-relative
                        word.sourceMediaPath = sourcePath;
                        word.speaker = @"Unknown";

                        @synchronized (self.mutableWords) {
                            [self.mutableWords addObject:word];
                        }
                        totalWords++;
                    }
                }
            }
        } @catch (NSException *e) {
            SpliceKit_log(@"[Transcript] Exception extracting results: %@", e.reason);
        }

        SpliceKit_log(@"[Transcript] Extracted %lu words from FCP native transcription", (unsigned long)totalWords);

        // Finalize on main thread
        dispatch_async(dispatch_get_main_queue(), ^{
            @synchronized (self.mutableWords) {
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

            self.spinner.hidden = YES;
            [self.spinner stopAnimation:nil];
            self.progressBar.hidden = YES;
            self.refreshButton.enabled = YES;
            self.deleteSilencesButton.enabled = (self.mutableSilences.count > 0);

            NSUInteger silenceCount = self.mutableSilences.count;
            [self updateStatusUI:[NSString stringWithFormat:@"%lu words, %lu pauses (FCP Native)",
                (unsigned long)self.mutableWords.count, (unsigned long)silenceCount]];

            SpliceKit_log(@"[Transcript] FCP Native complete: %lu words, %lu silences",
                          (unsigned long)self.mutableWords.count, (unsigned long)silenceCount);
            SpliceKitTranscriptDiag_logSummary(@"FCP Native",
                -[diagStartTime timeIntervalSinceNow],
                self.mutableWords.count, silenceCount, 0,
                self.errorMessage);
            [[NSNotificationCenter defaultCenter] postNotificationName:@"SpliceKitTranscriptDidComplete" object:self];
        });

    } @catch (NSException *e) {
        [self setErrorState:[NSString stringWithFormat:@"FCP Native error: %@. Try Apple Speech engine.", e.reason]];
    }
}

@end
