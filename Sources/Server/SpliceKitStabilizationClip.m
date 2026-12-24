//
//  SpliceKitStabilizationClip.m
//  Resolves the selected clip and source media.
//

#import "SpliceKitStabilizationInternal.h"

NSDictionary *SpliceKit_getStabilizationClip(SpliceKitStabilizationClip *clip) {
    __block id sequence = nil;
    __block id selectedClip = nil;
    __block CMTimeRange timelineRange = kCMTimeRangeInvalid;
    __block CMTimeRange clippedRange = kCMTimeRangeInvalid;
    __block CMTime mediaOrigin = kCMTimeInvalid;
    __block CMTime playhead = kCMTimeInvalid;
    __block CMTime frameDuration = kCMTimeInvalid;
    __block NSString *failure = @"Final Cut Pro is busy";
    SpliceKit_executeOnMainThread(^{
        id timeline = SpliceKit_getActiveTimelineModule();
        sequence = ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence));
        if (!sequence) { failure = @"No active timeline"; return; }

        NSArray *items = SpliceKit_mixerArrayFromContainer(((id (*)(id, SEL))objc_msgSend)(timeline, @selector(selectedItems)));
        selectedClip = items.firstObject;
        if (![selectedClip isKindOfClass:objc_getClass("FFAnchoredObject")] ||
            ((id (*)(id, SEL))objc_msgSend)(selectedClip, @selector(sequence)) != sequence ||
            ![selectedClip respondsToSelector:@selector(timelineRange)] ||
            ![selectedClip respondsToSelector:@selector(clippedRange)] ||
            ![selectedClip respondsToSelector:@selector(unclippedRange)]) {
            failure = @"Select a video clip before stabilizing";
            return;
        }

        timelineRange = ((CMTimeRange (*)(id, SEL))STRET_MSG)(selectedClip, @selector(timelineRange));
        clippedRange = ((CMTimeRange (*)(id, SEL))STRET_MSG)(selectedClip, @selector(clippedRange));
        mediaOrigin = ((CMTimeRange (*)(id, SEL))STRET_MSG)(selectedClip, @selector(unclippedRange)).start;
        playhead = ((CMTime (*)(id, SEL))STRET_MSG)(timeline, @selector(currentSequenceTime));
        if ([timeline respondsToSelector:@selector(sequenceFrameDuration)]) {
            frameDuration = ((CMTime (*)(id, SEL))STRET_MSG)(timeline, @selector(sequenceFrameDuration));
        }
        failure = nil;
    });
    if (failure) return @{@"error": failure};

    double duration = CMTimeGetSeconds(timelineRange.duration);
    double frameSeconds = CMTimeGetSeconds(frameDuration);
    if (!CMTIMERANGE_IS_VALID(clippedRange) || !CMTIMERANGE_IS_VALID(timelineRange) ||
        !CMTIME_IS_NUMERIC(clippedRange.start) || !CMTIME_IS_NUMERIC(mediaOrigin) ||
        !isfinite(duration) || duration <= 0 || !isfinite(frameSeconds) || frameSeconds <= 0) {
        return @{@"error": @"Could not read the clip range or project frame duration"};
    }
    if (!CMTIME_IS_NUMERIC(playhead) || !CMTimeRangeContainsTime(timelineRange, playhead)) {
        return @{@"error": @"Move the playhead inside the selected clip before stabilizing"};
    }
    if (duration > 120 || duration / frameSeconds > 7200) {
        return @{@"error": @"Subject stabilization supports up to two minutes or 7,200 frames per clip"};
    }

    BOOL timedOut = NO;
    NSString *urlString = SpliceKit_getMediaURLForClipWithTimeoutStatus(selectedClip, &timedOut);
    if (timedOut) return @{@"error": @"Timed out resolving the selected clip's media file"};
    NSURL *mediaURL = urlString ? [NSURL URLWithString:urlString] : nil;
    if (!mediaURL.isFileURL) return @{@"error": @"Could not find media file for selected clip"};

    *clip = (SpliceKitStabilizationClip){
        .sequence = sequence,
        .selectedClip = selectedClip,
        .mediaURL = mediaURL,
        .timelineRange = timelineRange,
        .clippedRange = clippedRange,
        .mediaOrigin = mediaOrigin,
        .playhead = playhead,
        .frameDuration = frameDuration,
    };
    return nil;
}
