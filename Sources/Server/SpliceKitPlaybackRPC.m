//
//  SpliceKitPlaybackRPC.m
//  Resolves player and audio contexts and handles playback actions, seeks, and position queries.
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
            id target = ((id (*)(id, SEL, SEL))objc_msgSend)(app, @selector(targetForAction:), sel);
            NSString *error = target ? SpliceKit_actionSignatureError(target, sel, NO) : nil;
            if (error) {
                result = @{@"error": error};
                return;
            }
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

            NSString *error = SpliceKit_actionSignatureError(player, sel, NO);
            if (error) {
                result = @{@"error": error};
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
        NSUInteger colon = [action rangeOfString:@":"].location;
        if (colon == NSNotFound) {
            selector = [action stringByAppendingString:@":"];
        } else if (colon == 0 || colon != action.length - 1) {
            return @{@"error": @"Playback action must have at most one trailing colon"};
        } else {
            selector = action;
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
