//
//  SpliceKitCaptionRPCTranscript.m
//  Exposes the transcript panel and its text-based editing tools through RPC.
//

#import "SpliceKitServerInternal.h"

#pragma mark - Transcript Handlers
//
// These proxy calls to SpliceKitTranscriptPanel for text-based editing.
// The transcript panel does the heavy lifting — transcribing audio, managing
// word/silence data, and performing timeline edits when words are deleted/moved.
// Most handlers just forward parameters and return the panel's result.
//
NSDictionary *SpliceKit_handleTranscriptOpen(NSDictionary *params) {
    NSString *fileURL = SpliceKit_jsonString(params[@"fileURL"]);
    if (params[@"fileURL"] && !fileURL.length) return @{@"error": @"fileURL must be a non-empty path"};
    NSNumber *force = SpliceKit_jsonNumber(params[@"forceRetranscribe"]);
    if (params[@"forceRetranscribe"] && !force) return @{@"error": @"forceRetranscribe must be a boolean"};
    NSNumber *timelineStart = SpliceKit_jsonNumber(params[@"timelineStart"]);
    NSNumber *trimStart = SpliceKit_jsonNumber(params[@"trimStart"]);
    NSNumber *trimDuration = SpliceKit_jsonNumber(params[@"trimDuration"]);
    if ((params[@"timelineStart"] && !timelineStart) || (params[@"trimStart"] && !trimStart) ||
        (params[@"trimDuration"] && !trimDuration)) {
        return @{@"error": @"timelineStart, trimStart and trimDuration must be finite numbers"};
    }
    __block BOOL startedTranscription = NO;
    __block BOOL restoredTranscript = NO;
    __block BOOL alreadyTranscribing = NO;

    SpliceKit_executeOnMainThread(^{
        SpliceKitTranscriptPanel *panel = [SpliceKitTranscriptPanel sharedPanel];
        [panel showPanel];

        if (panel.status == SpliceKitTranscriptStatusTranscribing) {
            alreadyTranscribing = YES;
        } else if (fileURL) {
            NSURL *url = [NSURL fileURLWithPath:fileURL];
            [panel transcribeFromURL:url timelineStart:timelineStart.doubleValue trimStart:trimStart.doubleValue
                        trimDuration:(trimDuration.doubleValue ?: HUGE_VAL)];
            startedTranscription = YES;
        } else if (!force.boolValue && panel.status == SpliceKitTranscriptStatusReady && panel.words.count > 0) {
            restoredTranscript = YES;
        } else {
            [panel transcribeTimeline];
            startedTranscription = YES;
        }
    });

    if (startedTranscription) {
        return @{
            @"status": @"ok",
            @"message": @"Transcript panel opened. Transcription started. Use transcript.getState to check progress.",
            @"transcriptionStarted": @YES,
        };
    }
    if (alreadyTranscribing) {
        return @{
            @"status": @"ok",
            @"message": @"Transcript panel opened. Transcription already in progress. Use transcript.getState to check progress.",
            @"transcriptionStarted": @NO,
        };
    }
    return @{
        @"status": @"ok",
        @"message": restoredTranscript ? @"Transcript panel opened. Restored persisted transcript." : @"Transcript panel opened.",
        @"transcriptionStarted": @NO,
    };
}

NSDictionary *SpliceKit_handleTranscriptClose(NSDictionary *params) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [[SpliceKitTranscriptPanel sharedPanel] hidePanel];
    });
    return @{@"status": @"ok"};
}

NSDictionary *SpliceKit_handleTranscriptGetState(NSDictionary *params) {
    return [[SpliceKitTranscriptPanel sharedPanel] getState];
}

NSDictionary *SpliceKit_handleTranscriptDeleteWords(NSDictionary *params) {
    NSUInteger startIndex = [params[@"startIndex"] unsignedIntegerValue];
    NSUInteger count = [params[@"count"] unsignedIntegerValue];
    if (count == 0) return @{@"error": @"count must be > 0"};

    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        result = [[SpliceKitTranscriptPanel sharedPanel] deleteWordsFromIndex:startIndex count:count];
    });
    return result ?: @{@"error": @"Operation failed"};
}

NSDictionary *SpliceKit_handleTranscriptMoveWords(NSDictionary *params) {
    NSUInteger startIndex = [params[@"startIndex"] unsignedIntegerValue];
    NSUInteger count = [params[@"count"] unsignedIntegerValue];
    NSUInteger destIndex = [params[@"destIndex"] unsignedIntegerValue];
    if (count == 0) return @{@"error": @"count must be > 0"};

    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        result = [[SpliceKitTranscriptPanel sharedPanel] moveWordsFromIndex:startIndex count:count toIndex:destIndex];
    });
    return result ?: @{@"error": @"Operation failed"};
}

NSDictionary *SpliceKit_handleTranscriptSearch(NSDictionary *params) {
    NSString *query = SpliceKit_jsonString(params[@"query"]);
    if (!query.length) return @{@"error": @"query is required"};
    return [[SpliceKitTranscriptPanel sharedPanel] searchTranscript:query];
}

NSDictionary *SpliceKit_handleTranscriptDeleteSilences(NSDictionary *params) {
    double minDuration = [params[@"minDuration"] doubleValue]; // 0 = delete all

    __block NSDictionary *result = nil;
    result = [[SpliceKitTranscriptPanel sharedPanel] deleteSilencesLongerThan:minDuration];
    return result ?: @{@"error": @"Operation failed"};
}

NSDictionary *SpliceKit_handleTranscriptSetSilenceThreshold(NSDictionary *params) {
    NSNumber *threshold = SpliceKit_jsonNumber(params[@"threshold"]);
    if (threshold.doubleValue <= 0) return @{@"error": @"threshold must be > 0"};

    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        SpliceKitTranscriptPanel *panel = [SpliceKitTranscriptPanel sharedPanel];
        panel.silenceThreshold = threshold.doubleValue;
        NSUInteger count = [panel redetectSilencesAndRefreshUI];
        result = @{@"status": @"ok", @"silenceThreshold": threshold, @"silenceCount": @(count)};
    });
    return result ?: @{@"error": @"Could not update silence threshold"};
}

NSDictionary *SpliceKit_handleTranscriptSetEngine(NSDictionary *params) {
    NSString *engineName = SpliceKit_jsonString(params[@"engine"]);
    if (!engineName.length) return @{@"error": @"engine is required ('fcpNative', 'appleSpeech', 'parakeetV3', 'parakeetV2')"};

    SpliceKitTranscriptEngine engine;
    NSString *model = nil;
    if ([engineName isEqualToString:@"fcpNative"]) {
        engine = SpliceKitTranscriptEngineFCPNative;
    } else if ([engineName isEqualToString:@"appleSpeech"]) {
        engine = SpliceKitTranscriptEngineAppleSpeech;
    } else if ([engineName isEqualToString:@"parakeetV3"] || [engineName isEqualToString:@"parakeet"]) {
        engine = SpliceKitTranscriptEngineParakeet;
        model = @"v3";
    } else if ([engineName isEqualToString:@"parakeetV2"]) {
        engine = SpliceKitTranscriptEngineParakeet;
        model = @"v2";
    } else {
        return @{@"error": @"Unknown engine. Use 'fcpNative', 'appleSpeech', 'parakeetV3', or 'parakeetV2'"};
    }

    __block BOOL updated = NO;
    SpliceKit_executeOnMainThread(^{
        SpliceKitTranscriptPanel *panel = [SpliceKitTranscriptPanel sharedPanel];
        panel.engine = engine;
        if (model) panel.parakeetModelVersion = model;
        updated = YES;
    });
    return updated ? @{@"status": @"ok", @"engine": engineName} : @{@"error": @"Could not update transcript engine"};
}

NSDictionary *SpliceKit_handleTranscriptSetSpeaker(NSDictionary *params) {
    NSString *speaker = SpliceKit_jsonString(params[@"speaker"]);
    NSNumber *start = SpliceKit_jsonNumber(params[@"startIndex"]);
    NSNumber *length = SpliceKit_jsonNumber(params[@"count"]);
    if (!speaker.length) return @{@"error": @"speaker name is required"};
    if ((params[@"startIndex"] && !start) || start.doubleValue < 0) return @{@"error": @"startIndex must be >= 0"};
    if (length.doubleValue <= 0 || length.unsignedIntegerValue == 0) return @{@"error": @"count must be > 0"};
    NSUInteger startIndex = start.unsignedIntegerValue;
    NSUInteger count = length.unsignedIntegerValue;

    __block BOOL updated = NO;
    SpliceKit_executeOnMainThread(^{
        [[SpliceKitTranscriptPanel sharedPanel] setSpeaker:speaker forWordsFrom:startIndex count:count];
        updated = YES;
    });
    return updated ? @{@"status": @"ok", @"speaker": speaker, @"startIndex": @(startIndex), @"count": @(count)}
                   : @{@"error": @"Could not update speaker"};
}
