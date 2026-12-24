//
//  SpliceKitPlaybackRPCFrameStep.m
//  Reads and sets the edit playhead and steps across frames.
//

#import "SpliceKitServerInternal.h"

CMTime SpliceKit_readEditTime(id object, SEL selector) {
    if (![object respondsToSelector:selector]) return kCMTimeInvalid;
    return ((CMTime (*)(id, SEL))STRET_MSG)(object, selector);
}

BOOL SpliceKit_setEditPlayhead(id timeline, CMTime time) {
    SEL selector = @selector(setPlayheadTime:);
    if (![timeline respondsToSelector:selector] || !CMTIME_IS_NUMERIC(time)) return NO;
    ((void (*)(id, SEL, CMTime))objc_msgSend)(timeline, selector, time);
    return YES;
}

BOOL SpliceKit_waitForEditPlayhead(id timeline, CMTime target, NSTimeInterval maxWait) {
    return SpliceKit_spinUntil(maxWait, ^BOOL{
        CMTime current = SpliceKit_readEditTime(timeline, @selector(playheadTime));
        return CMTIME_IS_NUMERIC(current) && CMTimeCompare(current, target) == 0;
    });
}

id SpliceKit_editModelLock(id object) {
    static id (*modelLockFromRef)(id);
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        modelLockFromRef = (id (*)(id))dlsym(RTLD_DEFAULT, "FFModelLockFromRef");
    });
    return modelLockFromRef ? modelLockFromRef(object) : nil;
}

static BOOL SpliceKit_roundStepTime(id skimmable, SEL selector, CMTime *time) {
    id lock = SpliceKit_editModelLock(skimmable);
    if (![lock respondsToSelector:@selector(_readLock)] ||
        ![lock respondsToSelector:@selector(_readUnlock)] ||
        ![skimmable respondsToSelector:selector]) return NO;
    ((void (*)(id, SEL))objc_msgSend)(lock, @selector(_readLock));
    @try {
        return ((BOOL (*)(id, SEL, CMTime *, int, NSError **))objc_msgSend)(
            skimmable, selector, time, 0, NULL) && CMTIME_IS_NUMERIC(*time);
    } @finally {
        ((void (*)(id, SEL))objc_msgSend)(lock, @selector(_readUnlock));
    }
}

static id SpliceKit_stepPlayerModule(SEL action) {
    id target = [NSApp targetForAction:action to:nil from:nil];
    SEL routeSel = @selector(moduleForAction:);
    typedef id (*RouteFn)(id, SEL, SEL);
    RouteFn route = (RouteFn)objc_msgSend;

    // PEAppController's forwarding order is editActionMgr, then moduleForAction:.
    if (target && [target isMemberOfClass:objc_getClass("PEAppController")]) {
        SEL managerSel = @selector(editActionMgr);
        if (class_getInstanceMethod([target class], action) ||
            ![target respondsToSelector:managerSel] || ![target respondsToSelector:routeSel] ||
            [((id (*)(id, SEL))objc_msgSend)(target, managerSel) respondsToSelector:action]) return nil;
        target = route(target, routeSel, action);
    }

    if (target && [target isMemberOfClass:objc_getClass("PEEditorContainerModule")]) {
        // Ten-frame actions are inherited from LKViewModule's forwarding
        // machinery; unlike the one-frame wrappers they don't pause skimming.
        if (!class_getInstanceMethod([target class], action)) {
            return [target respondsToSelector:routeSel] ? route(target, routeSel, action) : nil;
        }
        SEL pauseSel = @selector(pauseSkimmingForPlayback);
        SEL modulesSel = @selector(targetModules);
        if ((action != @selector(stepForward:) && action != @selector(stepBackward:)) ||
            ![target respondsToSelector:pauseSel] || ![target respondsToSelector:modulesSel]) return nil;

        // The one-frame wrappers pause skimming before forwarding to the
        // first eligible player, so resolve the live target afterward.
        ((void (*)(id, SEL))objc_msgSend)(target, pauseSel);
        for (id branch in ((id (*)(id, SEL))objc_msgSend)(target, modulesSel)) {
            if (![branch respondsToSelector:routeSel]) return nil;
            id module = route(branch, routeSel, action);
            if (module) return module;
        }
        return nil;
    }
    return target;
}

BOOL SpliceKit_tryStepFrames(NSString *action, NSInteger repeat) {
    if (repeat <= 1) return NO;
    BOOL forward = [action isEqualToString:@"nextFrame"] || [action isEqualToString:@"nextFrame10"];
    BOOL ten = [action isEqualToString:@"nextFrame10"] || [action isEqualToString:@"prevFrame10"];
    if (!forward && !ten && ![action isEqualToString:@"prevFrame"]) return NO;

    SEL stepAction = forward ? (ten ? @selector(stepForward10Frames:) : @selector(stepForward:))
                             : (ten ? @selector(stepBackward10Frames:) : @selector(stepBackward:));
    id module = SpliceKit_stepPlayerModule(stepAction);
    Class moduleClass = objc_getClass("FFPlayerModule");
    if (!moduleClass || ![module isMemberOfClass:moduleClass]) return NO;

    SEL playerSel = @selector(player);
    SEL seekSel = @selector(_stepToTime:);
    if (![module respondsToSelector:@selector(skimmable)] || ![module respondsToSelector:playerSel] ||
        ![module respondsToSelector:seekSel] || ![module respondsToSelector:@selector(context)] ||
        ![module respondsToSelector:@selector(isSkimming)] ||
        ((BOOL (*)(id, SEL))objc_msgSend)(module, @selector(isSkimming))) return NO;

    // Native frame actions round with the project's skimmable model, not
    // the separate render provider returned by -provider.
    id skimmable = ((id (*)(id, SEL))objc_msgSend)(module, @selector(skimmable));
    if (![skimmable respondsToSelector:@selector(isProject)] ||
        !((BOOL (*)(id, SEL))objc_msgSend)(skimmable, @selector(isProject))) return NO;
    id player = ((id (*)(id, SEL))objc_msgSend)(module, playerSel);
    id context = ((id (*)(id, SEL))objc_msgSend)(module, @selector(context));
    if (![context respondsToSelector:@selector(showMagicFrame)]) return NO;

    // Flexo's four step actions use the first CMTime in the playback snapshot.
    typedef struct {
        CMTime current, unadjusted;
        double intendedRate, timebaseRate;
        BOOL flag;
    } PlaybackSnapshot;
    SEL snapshotSel = @selector(playbackStateSnapshot);
    if (![player respondsToSelector:snapshotSel]) return NO;
    PlaybackSnapshot snapshot = ((PlaybackSnapshot (*)(id, SEL))STRET_MSG)(player, snapshotSel);
    if (snapshot.intendedRate != 0 || snapshot.timebaseRate != 0) return NO;

    CMTime frame = SpliceKit_readEditTime(player, @selector(frameDuration));
    CMTime step = SpliceKit_readEditTime(player, @selector(stepDuration));
    CMTime start = SpliceKit_readEditTime(module, @selector(mediaStart));
    CMTime duration = SpliceKit_readEditTime(module, @selector(mediaDuration));
    if (!CMTIME_IS_NUMERIC(frame) || frame.value <= 0 || !CMTIME_IS_NUMERIC(step) ||
        CMTimeCompare(frame, step) != 0 || !CMTIME_IS_NUMERIC(start) ||
        !CMTIME_IS_NUMERIC(duration) || duration.value <= 0 || !CMTIME_IS_NUMERIC(snapshot.current)) return NO;

    SEL floorSel = @selector(floorTime:temporalResolutionMode:error:);
    SEL roundSel = forward ? floorSel : @selector(ceilingTime:temporalResolutionMode:error:);
    CMTime aligned = snapshot.current;
    if (!SpliceKit_roundStepTime(skimmable, roundSel, &aligned)) return NO;
    CMTime ticks = CMTimeConvertScale(aligned, frame.timescale, kCMTimeRoundingMethod_Default);
    if (ticks.epoch != 0 || ticks.value % frame.value != 0 || CMTimeCompare(ticks, aligned) != 0) return NO;

    // Use wide integers for repeat * frame and clamp by the same UI bounds
    // as stepForward:/stepBackward: (ten-frame forward has no magic frame).
    __int128 steps = (__int128)repeat * (ten ? 10 : 1);
    __int128 delta = steps > UINT64_MAX / frame.value ? UINT64_MAX : steps * frame.value;
    __int128 targetValue = (__int128)ticks.value + (forward ? delta : -delta);
    CMTime target;
    if (forward) {
        CMTime end = CMTimeAdd(start, duration);
        if (!ten && ((BOOL (*)(id, SEL))objc_msgSend)(context, @selector(showMagicFrame))) {
            end = CMTimeAdd(end, frame);
        }
        if (!CMTIME_IS_NUMERIC(end) || end.value == INT64_MIN) return NO;
        if (targetValue > INT64_MAX ||
            CMTimeCompare(CMTimeMake((int64_t)targetValue, frame.timescale), end) >= 0) {
            // Native ten-frame stepping with a segmented provider skips
            // this clamp. Keep its boundary behavior in the responder.
            if (ten) {
                SEL providerSel = @selector(provider);
                if (![module respondsToSelector:providerSel]) return NO;
                id provider = ((id (*)(id, SEL))objc_msgSend)(module, providerSel);
                if ([provider isMemberOfClass:objc_getClass("FFAnchoredObjectSegmentedProvider")]) return NO;
            }
            target = end;
            target.value--; // The end is exclusive, even on an exact frame boundary.
            if (!SpliceKit_roundStepTime(skimmable, floorSel, &target)) return NO;
        } else {
            target = CMTimeMake((int64_t)targetValue, frame.timescale);
        }
    } else {
        start = CMTimeMaximum(start, kCMTimeZero);
        target = targetValue < INT64_MIN ? start :
            CMTimeMaximum(CMTimeMake((int64_t)targetValue, frame.timescale), start);
    }
    ((void (*)(id, SEL, CMTime))objc_msgSend)(module, seekSel, target);
    return YES;
}
