//
//  SpliceKitStabilization.m
//  Subject stabilization (lock-on).
//

#import "SpliceKitStabilizationInternal.h"
#import "SpliceKitTimelineEdit.h"

static NSDictionary *SpliceKit_applyStabilizationKeyframes(const SpliceKitStabilizationClip *clip,
                                                           const SpliceKitStabilizationTracking *tracking) {
    NSArray *deltas = tracking->frameDeltas;
    NSUInteger count = MIN(deltas.count, 600);
    size_t width = tracking->imgWidth, height = tracking->imgHeight;
    int32_t timescale = clip->frameDuration.timescale;
    CMTimeRange clippedRange = clip->clippedRange;
    typedef struct { CMTime time; double x, y; } Keyframe;
    NSMutableData *keyframeData = [NSMutableData dataWithLength:count * sizeof(Keyframe)];
    Keyframe *keys = keyframeData.mutableBytes;
    for (NSUInteger i = 0; i < count; i++) {
        NSUInteger frame = count == 1 ? 0 : i * (deltas.count - 1) / (count - 1);
        NSUInteger first = frame < 2 ? 0 : frame - 2;
        NSUInteger last = MIN(frame + 2, deltas.count - 1);
        double x = 0, y = 0;
        for (NSUInteger j = first; j <= last; j++) {
            x -= [deltas[j][@"dx"] doubleValue];
            y += [deltas[j][@"dy"] doubleValue];
        }
        CMTime offset = CMTimeMakeWithSeconds([deltas[frame][@"time"] doubleValue], timescale);
        keys[i] = (Keyframe){
            CMTimeAdd(clippedRange.start, offset),
            width * fmax(-0.15, fmin(0.15, x / (last - first + 1))),
            height * fmax(-0.15, fmin(0.15, y / (last - first + 1))),
        };
    }

    id selected = clip->selectedClip;
    id originalSequence = clip->sequence;
    CMTimeRange originalTimelineRange = clip->timelineRange;
    CMTime mediaOrigin = clip->mediaOrigin;
    __block NSDictionary *effectInfo = nil;
    NSString *failure = SpliceKit_performTimelineEdit(@"Subject Stabilize", ^NSString *(id timeline, id sequence, id root) {
        if (sequence != originalSequence ||
            ((id (*)(id, SEL))objc_msgSend)(selected, @selector(sequence)) != sequence ||
            !CMTimeRangeEqual(originalTimelineRange, ((CMTimeRange (*)(id, SEL))STRET_MSG)(selected, @selector(timelineRange))) ||
            !CMTimeRangeEqual(clippedRange, ((CMTimeRange (*)(id, SEL))STRET_MSG)(selected, @selector(clippedRange))) ||
            CMTimeCompare(mediaOrigin, ((CMTimeRange (*)(id, SEL))STRET_MSG)(selected, @selector(unclippedRange)).start) != 0) {
            return @"The clip changed while stabilization was tracking. Try again.";
        }

        Class effects = objc_getClass("FFCutawayEffects");
        SEL transformSel = @selector(transformEffectForObject:createIfAbsent:);
        if (![effects respondsToSelector:transformSel]) return @"Transform effects are unavailable in this Final Cut Pro version";
        id effect = ((id (*)(Class, SEL, id, BOOL))objc_msgSend)(effects, transformSel, selected, NO);
        if (!effect) effect = ((id (*)(Class, SEL, id, BOOL))objc_msgSend)(effects, transformSel, selected, YES);
        SEL pos = @selector(setPixelPositionAtTime:curveX:curveY:curveZ:options:);
        SEL scale = @selector(setScaleAtTime:curveX:curveY:curveZ:options:);
        SEL read = @selector(getPixelPositionAtTime:x:y:z:);
        if (![effect respondsToSelector:pos]) return @"The clip does not have an editable transform effect";

        typedef void (*SetCurveFn)(id, SEL, CMTime, double, double, double, unsigned int);
        SetCurveFn setCurve = (SetCurveFn)objc_msgSend;
        const Keyframe *frames = keyframeData.bytes;
        for (NSUInteger i = 0; i < count; i++) {
            setCurve(effect, pos, frames[i].time, frames[i].x, frames[i].y, 0, 0);
        }
        BOOL hasScale = [effect respondsToSelector:scale];
        if (hasScale) setCurve(effect, scale, clippedRange.start, 1.05, 1.05, 1.0, 0);

        BOOL hasRead = [effect respondsToSelector:read];
        double x = NAN, y = NAN, z = NAN;
        if (hasRead) {
            ((void (*)(id, SEL, CMTime, double *, double *, double *))objc_msgSend)(effect, read, frames[count / 2].time, &x, &y, &z);
        }
        effectInfo = @{
            @"effectClass": NSStringFromClass([effect class]),
            @"hasSetPixelPosition": @YES,
            @"hasOffsetPixelPosition": @([effect respondsToSelector:@selector(offsetPixelPositionAtTime:deltaX:deltaY:deltaZ:options:)]),
            @"hasGetPixelPosition": @(hasRead),
            @"hasSetScale": @(hasScale),
            @"verifyPosX": isfinite(x) ? (id)@(x) : @"n/a",
            @"verifyPosY": isfinite(y) ? (id)@(y) : @"n/a",
        };
        return nil;
    });
    if (failure) return @{@"error": failure};

    double maxDx = 0, maxDy = 0;
    for (NSDictionary *delta in deltas) {
        maxDx = fmax(maxDx, fabs([delta[@"dx"] doubleValue]));
        maxDy = fmax(maxDy, fabs([delta[@"dy"] doubleValue]));
    }
    NSMutableDictionary *debug = [effectInfo mutableCopy];
    [debug addEntriesFromDictionary:@{
        @"maxDeltaX_normalized": @(maxDx), @"maxDeltaY_normalized": @(maxDy),
        @"maxDeltaX_pixels": @(maxDx * width), @"maxDeltaY_pixels": @(maxDy * height),
        @"imgSize": [NSString stringWithFormat:@"%zux%zu", width, height],
    }];
    return @{
        @"status": @"ok",
        @"framesTracked": @(tracking->frameCount),
        @"keyframesApplied": @(count),
        @"clipDuration": @(CMTimeGetSeconds(originalTimelineRange.duration)),
        @"referencePosition": @{@"x": @(tracking->refCenterX), @"y": @(tracking->refCenterY)},
        @"debug": debug,
    };
}

NSDictionary *SpliceKit_handleSubjectStabilize(NSDictionary *params) {
    if ([NSThread isMainThread]) return @{@"error": @"Subject stabilization must run off the main thread"};
    @try {
        SpliceKitStabilizationClip clip = {0};
        NSDictionary *failure = SpliceKit_getStabilizationClip(&clip);
        if (failure) return failure;
        SpliceKitStabilizationTracking tracking = {0};
        failure = SpliceKit_trackStabilizationSubject(&clip, &tracking);
        return failure ?: SpliceKit_applyStabilizationKeyframes(&clip, &tracking);
    } @catch (NSException *e) {
        return @{@"error": [NSString stringWithFormat:@"Subject stabilization failed: %@", e.reason ?: e.name]};
    }
}
