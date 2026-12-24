//
//  SpliceKitPlaybackRPC.m
//  playback.* handlers and the configurable J/L speed ladder.
//

#import "SpliceKitServerInternal.h"

static NSDictionary *SpliceKit_sendPlayerAction(NSString *selectorName);

static id SpliceKit_getAppDelegate(void) {
    id app = ((id (*)(id, SEL))objc_msgSend)(
        objc_getClass("NSApplication"), @selector(sharedApplication));
    return app ? ((id (*)(id, SEL))objc_msgSend)(app, @selector(delegate)) : nil;
}

static id SpliceKit_getCompareViewerContainer(void) {
    id delegate = SpliceKit_getAppDelegate();
    SEL compareSel = NSSelectorFromString(@"compareViewer");
    if (delegate && [delegate respondsToSelector:compareSel]) {
        id viewer = ((id (*)(id, SEL))objc_msgSend)(delegate, compareSel);
        if (viewer) return viewer;
    }
    return nil;
}

static id SpliceKit_getContextFromPlayerContainer(id container) {
    if (!container) return nil;

    SEL contextSel = NSSelectorFromString(@"context");
    if ([container respondsToSelector:contextSel]) {
        id context = ((id (*)(id, SEL))objc_msgSend)(container, contextSel);
        if (context) return context;
    }

    for (NSString *playerSelName in @[@"viewerPlayerModule", @"canvasPlayerModule", @"_activePlayerModule"]) {
        SEL playerSel = NSSelectorFromString(playerSelName);
        if (![container respondsToSelector:playerSel]) continue;

        id playerModule = ((id (*)(id, SEL))objc_msgSend)(container, playerSel);
        if (!playerModule) continue;
        if (![playerModule respondsToSelector:contextSel]) continue;

        id context = ((id (*)(id, SEL))objc_msgSend)(playerModule, contextSel);
        if (context) return context;
    }

    return nil;
}

static id SpliceKit_getPlayerModuleFromPlayerContainer(id container) {
    if (!container) return nil;

    for (NSString *selName in @[@"viewerPlayerModule", @"canvasPlayerModule", @"_activePlayerModule"]) {
        SEL sel = NSSelectorFromString(selName);
        if (![container respondsToSelector:sel]) continue;

        id playerModule = ((id (*)(id, SEL))objc_msgSend)(container, sel);
        if (playerModule) return playerModule;
    }

    SEL modulesSel = NSSelectorFromString(@"playerModules");
    if ([container respondsToSelector:modulesSel]) {
        id modules = ((id (*)(id, SEL))objc_msgSend)(container, modulesSel);
        SEL firstSel = NSSelectorFromString(@"firstObject");
        if (modules && [modules respondsToSelector:firstSel]) {
            id firstPlayerModule = ((id (*)(id, SEL))objc_msgSend)(modules, firstSel);
            if (firstPlayerModule) return firstPlayerModule;
        }
    }

    return nil;
}

// Get the FFPlayerModule from editor container
id SpliceKit_getPlayerModule(void) {
    id container = SpliceKit_getEditorContainer();

    // Try playerModule or editorModule.playerModule
    SEL pmSel = NSSelectorFromString(@"playerModule");
    if (container && [container respondsToSelector:pmSel]) {
        return ((id (*)(id, SEL))objc_msgSend)(container, pmSel);
    }
    // Try through editorModule
    SEL emSel = NSSelectorFromString(@"editorModule");
    if (container && [container respondsToSelector:emSel]) {
        id editor = ((id (*)(id, SEL))objc_msgSend)(container, emSel);
        if (editor && [editor respondsToSelector:pmSel]) {
            return ((id (*)(id, SEL))objc_msgSend)(editor, pmSel);
        }
    }

    id compareViewer = SpliceKit_getCompareViewerContainer();
    id compareViewerPlayer = SpliceKit_getPlayerModuleFromPlayerContainer(compareViewer);
    if (compareViewerPlayer) return compareViewerPlayer;

    return nil;
}

// Resolve the playback context used by the active timeline/player.
id SpliceKit_getPlaybackContext(void) {
    id timeline = SpliceKit_getActiveTimelineModule();
    SEL contextSel = NSSelectorFromString(@"context");
    if (timeline && [timeline respondsToSelector:contextSel]) {
        id context = ((id (*)(id, SEL))objc_msgSend)(timeline, contextSel);
        if (context) return context;
    }

    SEL selectionContextSel = NSSelectorFromString(@"selectionContext");
    if (timeline && [timeline respondsToSelector:selectionContextSel]) {
        id context = ((id (*)(id, SEL))objc_msgSend)(timeline, selectionContextSel);
        if (context) return context;
    }

    id playerModule = SpliceKit_getPlayerModule();
    if (playerModule && [playerModule respondsToSelector:contextSel]) {
        id context = ((id (*)(id, SEL))objc_msgSend)(playerModule, contextSel);
        if (context) return context;
    }

    id compareViewer = SpliceKit_getCompareViewerContainer();
    id compareViewerContext = SpliceKit_getContextFromPlayerContainer(compareViewer);
    if (compareViewerContext) return compareViewerContext;

    return nil;
}

static id SpliceKit_getAudioDestFromContext(id context) {
    if (!context) return nil;

    SEL audioDestSel = NSSelectorFromString(@"audioDest");
    if ([context respondsToSelector:audioDestSel]) {
        id audioDest = ((id (*)(id, SEL))objc_msgSend)(context, audioDestSel);
        if (audioDest) return audioDest;
    }

    Ivar ivar = class_getInstanceVariable([context class], "_audioDest");
    if (ivar) {
        id audioDest = object_getIvar(context, ivar);
        if (audioDest) return audioDest;
    }

    @try {
        id audioDest = [context valueForKey:@"audioDest"];
        if (audioDest) return audioDest;
    } @catch (NSException *e) {}

    return nil;
}

// The playback context owns the program-output audio destination.
id SpliceKit_getMasterAudioDest(void) {
    id timeline = SpliceKit_getActiveTimelineModule();
    SEL contextSel = NSSelectorFromString(@"context");
    if (timeline && [timeline respondsToSelector:contextSel]) {
        id context = ((id (*)(id, SEL))objc_msgSend)(timeline, contextSel);
        id audioDest = SpliceKit_getAudioDestFromContext(context);
        if (audioDest) return audioDest;
    }

    SEL selectionContextSel = NSSelectorFromString(@"selectionContext");
    if (timeline && [timeline respondsToSelector:selectionContextSel]) {
        id context = ((id (*)(id, SEL))objc_msgSend)(timeline, selectionContextSel);
        id audioDest = SpliceKit_getAudioDestFromContext(context);
        if (audioDest) return audioDest;
    }

    id playerModule = SpliceKit_getPlayerModule();
    if (playerModule && [playerModule respondsToSelector:contextSel]) {
        id context = ((id (*)(id, SEL))objc_msgSend)(playerModule, contextSel);
        id audioDest = SpliceKit_getAudioDestFromContext(context);
        if (audioDest) return audioDest;
    }

    id compareViewer = SpliceKit_getCompareViewerContainer();
    id compareViewerContext = SpliceKit_getContextFromPlayerContainer(compareViewer);
    id compareViewerAudioDest = SpliceKit_getAudioDestFromContext(compareViewerContext);
    if (compareViewerAudioDest) return compareViewerAudioDest;

    id fallbackContext = SpliceKit_getPlaybackContext();
    id fallbackAudioDest = SpliceKit_getAudioDestFromContext(fallbackContext);
    if (fallbackAudioDest) return fallbackAudioDest;

    return nil;
}

// Send action via NSApp.sendAction:to:from: (goes through responder chain)
NSDictionary *SpliceKit_sendAppAction(NSString *selectorName) {
    __block NSDictionary *result = nil;

    SpliceKit_executeOnMainThread(^{
        @try {
            id app = ((id (*)(id, SEL))objc_msgSend)(
                objc_getClass("NSApplication"), @selector(sharedApplication));
            SEL sel = NSSelectorFromString(selectorName);
            BOOL sent = ((BOOL (*)(id, SEL, SEL, id, id))objc_msgSend)(
                app, @selector(sendAction:to:from:), sel, nil, nil);
            if (sent) {
                result = @{@"action": selectorName, @"status": @"ok"};
            } else {
                result = @{@"error": [NSString stringWithFormat:
                    @"No responder handled %@", selectorName]};
            }
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });

    return result;
}

// Send action to the player module specifically
static NSDictionary *SpliceKit_sendPlayerAction(NSString *selectorName) {
    __block NSDictionary *result = nil;

    SpliceKit_executeOnMainThread(^{
        @try {
            id player = SpliceKit_getPlayerModule();
            if (!player) {
                result = @{@"error": @"No player module found"};
                return;
            }

            SEL sel = NSSelectorFromString(selectorName);
            if (![player respondsToSelector:sel]) {
                result = @{@"error": [NSString stringWithFormat:
                    @"Player module does not respond to %@", selectorName]};
                return;
            }

            ((void (*)(id, SEL, id))objc_msgSend)(player, sel, nil);
            result = @{@"action": selectorName, @"status": @"ok"};
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });

    return result;
}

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

NSDictionary *SpliceKit_handlePlayback(NSDictionary *params) {
    NSString *action = params[@"action"];
    if (![action isKindOfClass:[NSString class]] || action.length == 0) {
        return @{@"error": @"action parameter required"};
    }

    // All playback actions go through the responder chain (NSApp.sendAction:to:from:)
    // This is how FCP's menu items work - they route to FFPlayerModule,
    // PEEditorContainerModule, etc. automatically.
    static NSDictionary *actionMap;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        actionMap = @{
        @"playPause":         @"playPause:",
        @"goToStart":         @"gotoStart:",
        @"goToEnd":           @"gotoEnd:",
        @"nextFrame":         @"stepForward:",
        @"prevFrame":         @"stepBackward:",
        @"nextFrame10":       @"stepForward10Frames:",
        @"prevFrame10":       @"stepBackward10Frames:",
        @"playAroundCurrent": @"playAroundCurrentFrame:",
        @"playFromStart":    @"playFromStart:",
        @"playInToOut":      @"playInToOut:",
        @"playReverse":      @"playReverse:",
        @"stopPlaying":      @"stopPlaying:",
        @"loop":             @"loop:",
        @"fastForward":      @"fastForward:",
        @"rewind":           @"rewind:",
        // Named rate presets (JKL-style)
        @"playRate1X":        @"playRate1X:",
        @"playRate2X":        @"playRate2X:",
        @"playRate4X":        @"playRate4X:",
        @"playRate8X":        @"playRate8X:",
        @"playRate16X":       @"playRate16X:",
        @"playRate32X":       @"playRate32X:",
        @"playRateHalf":      @"playRateHalf:",
        @"playRateMinusHalf": @"playRateMinusHalf:",
        @"playRateMinus1X":   @"playRateMinus1X:",
        @"playRateMinus2X":   @"playRateMinus2X:",
        @"playRateMinus32X":  @"playRateMinus32X:",
        };
    });

    NSString *selector = actionMap[action];
    if (!selector) {
        selector = action;
        if (![selector hasSuffix:@":"]) {
            selector = [selector stringByAppendingString:@":"];
        }
    }

    return SpliceKit_sendAppAction(selector);
}

NSDictionary *SpliceKit_handlePlaybackSeek(NSDictionary *params) {
    NSNumber *seconds = params[@"seconds"];
    if (![seconds respondsToSelector:@selector(doubleValue)] || !isfinite(seconds.doubleValue)) {
        return @{@"error": @"finite seconds parameter required"};
    }

    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            id timeline = SpliceKit_getActiveTimelineModule();
            if (!timeline) {
                result = @{@"error": @"No active timeline module"};
                return;
            }

            double secs = seconds.doubleValue;
            SpliceKit_CMTime time = SpliceKit_buildCMTime(secs, timeline);
            if (SpliceKit_setEditPlayhead(timeline, CMTimeMake(time.value, time.timescale))) {
                result = @{
                    @"status": @"ok",
                    @"seconds": @(secs),
                    @"time": SpliceKit_serializeCMTime(time),
                };
            } else {
                result = @{@"error": @"Timeline module cannot seek to that time"};
            }
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result ?: @{@"error": @"Failed to seek"};
}

NSDictionary *SpliceKit_handlePlaybackGetPosition(NSDictionary *params) {
    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            id timeline = SpliceKit_getActiveTimelineModule();
            if (!timeline) { result = @{@"error": @"No active timeline module"}; return; }

            // Read playhead time
            SEL phSel = NSSelectorFromString(@"playheadTime");
            if ([timeline respondsToSelector:phSel]) {
                SpliceKit_CMTime pht = ((SpliceKit_CMTime (*)(id, SEL))STRET_MSG)(timeline, phSel);
                double seconds = (pht.timescale > 0) ? (double)pht.value / pht.timescale : 0;

                NSMutableDictionary *r = [NSMutableDictionary dictionary];
                r[@"seconds"] = @(seconds);
                r[@"time"] = SpliceKit_serializeCMTime(pht);

                // Also get sequence duration for context
                SEL seqSel = @selector(sequence);
                if ([timeline respondsToSelector:seqSel]) {
                    id sequence = ((id (*)(id, SEL))objc_msgSend)(timeline, seqSel);
                    if (sequence && [sequence respondsToSelector:@selector(duration)]) {
                        SpliceKit_CMTime dur = ((SpliceKit_CMTime (*)(id, SEL))STRET_MSG)(sequence, @selector(duration));
                        r[@"duration"] = SpliceKit_serializeCMTime(dur);
                    }
                    // Frame rate
                    SEL fdSel = NSSelectorFromString(@"frameDuration");
                    if (sequence && [sequence respondsToSelector:fdSel]) {
                        SpliceKit_CMTime fd = ((SpliceKit_CMTime (*)(id, SEL))STRET_MSG)(sequence, fdSel);
                        if (fd.timescale > 0 && fd.value > 0) {
                            r[@"frameRate"] = @((double)fd.timescale / fd.value);
                            r[@"frameDuration"] = SpliceKit_serializeCMTime(fd);
                        }
                    }
                }

                // Check if playing
                SEL playSel = NSSelectorFromString(@"isPlaying");
                if ([timeline respondsToSelector:playSel]) {
                    BOOL playing = ((BOOL (*)(id, SEL))objc_msgSend)(timeline, playSel);
                    r[@"isPlaying"] = @(playing);
                }

                // Read current playback rate from player
                // Try timeline -> player -> rate (FFPlayerModule path)
                SEL playerSel = NSSelectorFromString(@"player");
                id player = nil;
                // First try getting player from timeline module
                if ([timeline respondsToSelector:playerSel]) {
                    player = ((id (*)(id, SEL))objc_msgSend)(timeline, playerSel);
                }
                // Fallback: try FFPlayerModule from editor container
                if (!player) {
                    id pm = SpliceKit_getPlayerModule();
                    if (pm && [pm respondsToSelector:playerSel]) {
                        player = ((id (*)(id, SEL))objc_msgSend)(pm, playerSel);
                    }
                }
                if (player) {
                    SEL rateSel = NSSelectorFromString(@"rate");
                    if ([player respondsToSelector:rateSel]) {
                        double currentRate = ((double (*)(id, SEL))objc_msgSend)(player, rateSel);
                        r[@"rate"] = @(currentRate);
                    }
                }

                result = r;
            } else {
                result = @{@"error": @"Cannot read playhead time"};
            }
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result ?: @{@"error": @"Failed to get position"};
}

#pragma mark - Playback Speed Configuration
static NSString * const kSpliceKitLLadder = @"SpliceKitLLadder";
static NSString * const kSpliceKitJLadder = @"SpliceKitJLadder";

NSArray<NSNumber *> *SpliceKit_getLLadder(void) {
    NSArray *stored = [[NSUserDefaults standardUserDefaults] arrayForKey:kSpliceKitLLadder];
    if (stored.count > 0) return stored;
    return @[@1, @2, @4, @8, @16, @32];
}

void SpliceKit_setLLadder(NSArray<NSNumber *> *speeds) {
    [[NSUserDefaults standardUserDefaults] setObject:speeds forKey:kSpliceKitLLadder];
    SpliceKit_log(@"[Speed] L ladder set to: %@", speeds);
}

NSArray<NSNumber *> *SpliceKit_getJLadder(void) {
    NSArray *stored = [[NSUserDefaults standardUserDefaults] arrayForKey:kSpliceKitJLadder];
    if (stored.count > 0) return stored;
    return @[@1, @2, @4, @8, @16, @32];
}

void SpliceKit_setJLadder(NSArray<NSNumber *> *speeds) {
    [[NSUserDefaults standardUserDefaults] setObject:speeds forKey:kSpliceKitJLadder];
    SpliceKit_log(@"[Speed] J ladder set to: %@", speeds);
}

// Helper to set playback rate via responder chain (always works)
void SpliceKit_setPlaybackRate(float rate) {
    SpliceKit_executeOnMainThread(^{
        // playRate selectors go through the responder chain and route to FFPlayerModule
        NSDictionary *rateSelectors = @{
            @(0.5f): @"playRateHalf:", @(1.0f): @"playRate1X:",
            @(2.0f): @"playRate2X:", @(4.0f): @"playRate4X:",
            @(8.0f): @"playRate8X:", @(16.0f): @"playRate16X:",
            @(32.0f): @"playRate32X:", @(-1.0f): @"playRateMinus1X:",
            @(-2.0f): @"playRateMinus2X:", @(-32.0f): @"playRateMinus32X:",
        };
        NSString *sel = rateSelectors[@(rate)];
        if (sel) {
            SpliceKit_sendAppAction(sel);
        } else {
            // For non-standard rates, use fastForward/rewind which will use our swizzled ladder
            // Or try direct _playWithRate: on player module
            id playerModule = SpliceKit_getPlayerModule();
            if (playerModule) {
                SEL pwrSel = NSSelectorFromString(@"_playWithRate:");
                if ([playerModule respondsToSelector:pwrSel]) {
                    ((void (*)(id, SEL, float))objc_msgSend)(playerModule, pwrSel, rate);
                    return;
                }
            }
            // Last resort: closest standard rate
            float best = 1.0f;
            float bestDist = HUGE_VALF;
            for (NSNumber *key in rateSelectors) {
                float dist = fabsf([key floatValue] - rate);
                if (dist < bestDist) { bestDist = dist; best = [key floatValue]; }
            }
            SpliceKit_sendAppAction(rateSelectors[@(best)]);
        }
    });
}

NSDictionary *SpliceKit_handlePlaybackSetRate(NSDictionary *params) {
    NSNumber *rateNum = params[@"rate"];
    if (!rateNum) return @{@"error": @"rate parameter required"};
    float rate = [rateNum floatValue];
    SpliceKit_setPlaybackRate(rate);
    return @{@"status": @"ok", @"requestedRate": @(rate)};
}

NSDictionary *SpliceKit_handlePlaybackShuttle(NSDictionary *params) {
    NSString *direction = params[@"direction"];
    if (!direction) return @{@"error": @"direction parameter required (faster/slower/stop)"};
    if ([direction isEqualToString:@"stop"]) return SpliceKit_sendAppAction(@"stopPlaying:");
    // Just trigger the (swizzled) fastForward/rewind via responder chain
    if ([direction isEqualToString:@"faster"]) return SpliceKit_sendAppAction(@"fastForward:");
    return SpliceKit_sendAppAction(@"rewind:");
}

#pragma mark - Playback Speed Swizzle (J/L ladder)
//
// Swizzle fastForward: and rewind: on FFPlayerModule to use configurable speed
// ladders instead of the hardcoded 1→2→4→8→16→32 progression.
//
// The original logic: get current rate, find next power-of-two up/down, call _playWithRate:.
// Our replacement: same structure, but walk our configurable array instead.
//
static IMP sOrigFastForward = NULL;
static IMP sOrigRewind = NULL;

// Read a BOOL ivar from an object by name
static BOOL SpliceKit_readBoolIvar(id obj, const char *name) {
    Ivar ivar = class_getInstanceVariable(object_getClass(obj), name);
    if (!ivar) return NO;
    return *(BOOL *)((uint8_t *)(__bridge void *)obj + ivar_getOffset(ivar));
}

// Given a sorted ascending ladder and a current rate, find the next step up.
// Returns the first ladder value strictly greater than currentRate.
// If currentRate >= max, returns max (stay at top).
static float SpliceKit_nextLadderUp(NSArray<NSNumber *> *ladder, double currentRate) {
    for (NSNumber *speed in ladder) {
        if ([speed floatValue] > currentRate + 0.01f) return [speed floatValue];
    }
    return [ladder.lastObject floatValue];
}

// Given a sorted ascending ladder and a current rate (negative), find the next step down.
// ladder is stored positive, currentRate is negative.
// Returns the next more-negative value.
static float SpliceKit_nextLadderDown(NSArray<NSNumber *> *ladder, double currentRate) {
    // currentRate is negative (e.g. -2.0). Walk ladder to find next bigger absolute value.
    double absRate = fabs(currentRate);
    for (NSNumber *speed in ladder) {
        if ([speed floatValue] > absRate + 0.01f) return -[speed floatValue];
    }
    return -[ladder.lastObject floatValue];
}

static void SpliceKit_swizzled_fastForward(id self, SEL _cmd, id sender) {
    // Replicate K+L = step forward, and key-repeat filtering
    BOOL stopIsDown = SpliceKit_readBoolIvar(self, "_stopPlayingIsDown");

    if ([sender respondsToSelector:@selector(repeatCount)]) {
        NSInteger rc = ((NSInteger (*)(id, SEL))objc_msgSend)(sender, @selector(repeatCount));
        if (stopIsDown) {
            ((void (*)(id, SEL, id))objc_msgSend)(self, @selector(stepForward:), sender);
            return;
        }
        if (rc > 0) return; // ignore key repeats
    } else if (stopIsDown) {
        ((void (*)(id, SEL, id))objc_msgSend)(self, @selector(stepForward:), sender);
        return;
    }

    // End any step playback
    SEL endStepSel = NSSelectorFromString(@"_endStepPlayback");
    if ([self respondsToSelector:endStepSel])
        ((void (*)(id, SEL))objc_msgSend)(self, endStepSel);

    // Get current rate from FFPlayer
    double currentRate = 0.0;
    SEL playerSel = @selector(player);
    if ([self respondsToSelector:playerSel]) {
        id player = ((id (*)(id, SEL))objc_msgSend)(self, playerSel);
        if (player) {
            SEL rateSel = NSSelectorFromString(@"rate");
            if ([player respondsToSelector:rateSel])
                currentRate = ((double (*)(id, SEL))objc_msgSend)(player, rateSel);
        }
    }

    // Set loop range if not currently playing (required for playback to start)
    SEL isPlayingSel = NSSelectorFromString(@"isPlaying");
    BOOL playing = [self respondsToSelector:isPlayingSel]
        ? ((BOOL (*)(id, SEL))objc_msgSend)(self, isPlayingSel) : NO;
    if (!playing) {
        // Call original just for loop range setup, then override rate
        // Actually — just call playAtTime:rate: which _playWithRate: does internally.
        // The loop range is set by the original. Let's call original and override.
    }

    // Find next speed in the L ladder
    NSArray *ladder = SpliceKit_getLLadder();
    float nextRate;
    if (currentRate < 0.0) {
        // Playing in reverse → jump to first L speed
        nextRate = [ladder.firstObject floatValue];
    } else {
        nextRate = SpliceKit_nextLadderUp(ladder, currentRate);
    }

    if (fabsf(nextRate - (float)currentRate) > 0.01f) {
        SEL pwrSel = NSSelectorFromString(@"_playWithRate:");
        if ([self respondsToSelector:pwrSel])
            ((void (*)(id, SEL, float))objc_msgSend)(self, pwrSel, nextRate);
    }
}

static void SpliceKit_swizzled_rewind(id self, SEL _cmd, id sender) {
    BOOL stopIsDown = SpliceKit_readBoolIvar(self, "_stopPlayingIsDown");

    if ([sender respondsToSelector:@selector(repeatCount)]) {
        NSInteger rc = ((NSInteger (*)(id, SEL))objc_msgSend)(sender, @selector(repeatCount));
        if (stopIsDown) {
            ((void (*)(id, SEL, id))objc_msgSend)(self, @selector(stepBackward:), sender);
            return;
        }
        if (rc > 0) return;
    } else if (stopIsDown) {
        ((void (*)(id, SEL, id))objc_msgSend)(self, @selector(stepBackward:), sender);
        return;
    }

    SEL endStepSel = NSSelectorFromString(@"_endStepPlayback");
    if ([self respondsToSelector:endStepSel])
        ((void (*)(id, SEL))objc_msgSend)(self, endStepSel);

    double currentRate = 0.0;
    SEL playerSel = @selector(player);
    if ([self respondsToSelector:playerSel]) {
        id player = ((id (*)(id, SEL))objc_msgSend)(self, playerSel);
        if (player) {
            SEL rateSel = NSSelectorFromString(@"rate");
            if ([player respondsToSelector:rateSel])
                currentRate = ((double (*)(id, SEL))objc_msgSend)(player, rateSel);
        }
    }

    NSArray *ladder = SpliceKit_getJLadder();
    float nextRate;
    if (currentRate > 0.0) {
        // Playing forward → jump to first J speed (negative)
        nextRate = -[ladder.firstObject floatValue];
    } else {
        // Already in reverse → go deeper
        nextRate = SpliceKit_nextLadderDown(ladder, currentRate);
    }

    if (fabsf(nextRate - (float)currentRate) > 0.01f) {
        SEL pwrSel = NSSelectorFromString(@"_playWithRate:");
        if ([self respondsToSelector:pwrSel])
            ((void (*)(id, SEL, float))objc_msgSend)(self, pwrSel, nextRate);
    }
}

void SpliceKit_installPlaybackSpeedSwizzle(void) {
    Class cls = objc_getClass("FFPlayerModule");
    if (!cls) {
        SpliceKit_log(@"[Speed] FFPlayerModule not found — swizzle skipped");
        return;
    }

    Method ffMethod = class_getInstanceMethod(cls, @selector(fastForward:));
    if (ffMethod) {
        sOrigFastForward = method_setImplementation(ffMethod, (IMP)SpliceKit_swizzled_fastForward);
        SpliceKit_log(@"[Speed] Swizzled fastForward: on FFPlayerModule");
    }

    Method rwMethod = class_getInstanceMethod(cls, @selector(rewind:));
    if (rwMethod) {
        sOrigRewind = method_setImplementation(rwMethod, (IMP)SpliceKit_swizzled_rewind);
        SpliceKit_log(@"[Speed] Swizzled rewind: on FFPlayerModule");
    }
}
