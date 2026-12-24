//
//  SpliceKitTimelinePlayheadOverlay.m
//  Installs Smooth Scroll and observes timeline playhead time and playback transitions.
//  
//  Problem
//  -------
//  FCP's playhead updates are driven by FFContext.time changes
//  (timeRateChangedForContext:), not by CVDisplayLink. On a 24p or 30p
//  project the playhead steps at the source frame rate regardless of the
//  display's refresh rate. On a 120Hz ProMotion panel that reads as stutter.
//  
//  Approach
//  --------
//  Don't force TimelineKit to redraw at 120Hz — filmstrips and waveforms
//  re-layout on every step, which is expensive. Instead, move FCP's existing
//  TLKPlayheadMarker layer at display refresh rate by extrapolating forward
//  from the last observed (time, wallClock, rate) triple. Reusing the native
//  layer preserves FCP's exact artwork, focus, snapped, and accessibility
//  states; there is no second, differently-colored playhead to maintain.
//  
//  Extrapolation
//    t_now = t_last + (CACurrentMediaTime() - wallClock_last) * rate
//    x_now = [timelineView locationRangeForTime: t_now].location
//  
//  Observation
//    Swizzle -[TLKTimelineView _setPlayheadTime_NoKVO:animate:] to capture
//    every real playhead update. Read rate from the FFContext via
//    [timelineModule context].rate.
//  
//  On pause, the marker is snapped to FCP's authoritative playhead time and
//  normal TimelineKit positioning resumes.
//

#import "SpliceKitTimelinePlayheadOverlayInternal.h"

static NSString * const kDefTimelinePlayheadOverlay = @"SpliceKitTimelinePlayheadOverlay";

BOOL        sOverlayInstalled = NO;
static BOOL        sIsPlaying = NO;
static __weak NSView *sTimelineViewWeak = nil;     // last known FFProTimelineView / TLKTimelineView
__weak NSView *sPlaybackTimelineViewWeak = nil;
__weak CALayer *sNativePlayheadLayerWeak = nil;
static __weak id sPlaybackSourceWeak = nil;

NSInteger sTrackingDepth = 0;

// Last observed playhead state from the swizzle.
// Guarded by sObservedLock.
PO_CMTime  sObservedTime = {0};
CFTimeInterval sObservedWall = 0;
double     sObservedRate = 0.0;
os_unfair_lock sObservedLock = OS_UNFAIR_LOCK_INIT;

// The exact TLKTimelineView that received the most recent
// _setPlayheadTime_NoKVO:animate: swizzled call. Preferred over window-walking
// in the display-link tick because it's the object actually receiving
// playhead updates — no risk of ending up on a wrong timeline view when the
// dual-timeline panel is open. Set under sObservedLock.
static __weak NSView *sSwizzleCapturedViewWeak = nil;

static IMP sOrigSetPlayheadTimeNoKVO = NULL;

// ---- Helpers ----
static NSView *PO_findFFProTimelineView(NSView *root, NSInteger depth) {
    if (!root || depth > 20) return nil;
    if ([NSStringFromClass([root class]) isEqualToString:@"FFProTimelineView"]) return root;
    for (NSView *sub in root.subviews) {
        NSView *hit = PO_findFFProTimelineView(sub, depth + 1);
        if (hit) return hit;
    }
    return nil;
}

NSView *PO_currentTimelineView(void) {
    // Prefer the view captured in the swizzle — it's the one actually
    // receiving playhead updates right now, even across dual-timeline /
    // focus changes.
    NSView *fromSwizzle = sSwizzleCapturedViewWeak;
    if (fromSwizzle && fromSwizzle.window) {
        sTimelineViewWeak = fromSwizzle;
        return fromSwizzle;
    }
    NSView *existing = sTimelineViewWeak;
    if (existing && existing.window) return existing;
    for (NSWindow *w in [NSApp windows]) {
        NSString *cn = NSStringFromClass([w class]);
        if (![cn containsString:@"PEWindow"]) continue;
        NSView *hit = PO_findFFProTimelineView(w.contentView, 0);
        if (hit) {
            sTimelineViewWeak = hit;
            return hit;
        }
    }
    return nil;
}

// Query the active FFContext's current rate. During playback this is typically
// 1.0 (or the L/J speed); while paused it's 0.0.
static double PO_currentRate(void) {
    id tm = SpliceKit_getActiveTimelineModule();
    if (!tm) return 0.0;
    SEL ctxSel = NSSelectorFromString(@"context");
    if (![tm respondsToSelector:ctxSel]) return 0.0;
    id ctx = ((id (*)(id, SEL))objc_msgSend)(tm, ctxSel);
    if (!ctx) return 0.0;
    SEL rateSel = NSSelectorFromString(@"rate");
    if (![ctx respondsToSelector:rateSel]) return 0.0;
    return ((double (*)(id, SEL))objc_msgSend)(ctx, rateSel);
}

static void PO_seedObservationFromView(NSView *view) {
    if (!view) return;
    SEL phSel = @selector(playheadTime);
    if (![view respondsToSelector:phSel]) return;
    @try {
        PO_CMTime t = ((PO_CMTime (*)(id, SEL))PO_STRET)(view, phSel);
        if (t.timescale <= 0) return;
        double rate = PO_currentRate();
        CFTimeInterval wallTime = CACurrentMediaTime();
        os_unfair_lock_lock(&sObservedLock);
        sObservedTime = t;
        sObservedWall = wallTime;
        sObservedRate = rate;
        os_unfair_lock_unlock(&sObservedLock);
    } @catch (...) {}
}

// ---- Swizzled -[TLKTimelineView _setPlayheadTime_NoKVO:animate:] ----
static void SpliceKit_swizzled_setPlayheadTimeNoKVO(id self_, SEL _cmd,
                                                     PO_CMTime time, BOOL animate) {
    // Call original FIRST so the real UI updates as normal. Then capture.
    ((void (*)(id, SEL, PO_CMTime, BOOL))sOrigSetPlayheadTimeNoKVO)(self_, _cmd, time, animate);
    if (![NSThread isMainThread] || !sOverlayInstalled) return;

    // While a playback session is active, ignore updates belonging to a
    // different timeline/player. Global PEPlayer notifications can cover the
    // browser and a secondary timeline too; allowing either to replace our
    // captured view made the playhead jump between windows.
    NSView *playbackView = sPlaybackTimelineViewWeak;
    if (sIsPlaying && playbackView && self_ != playbackView) return;

    double rate = PO_currentRate();
    CFTimeInterval now = CACurrentMediaTime();

    os_unfair_lock_lock(&sObservedLock);
    sObservedTime = time;
    sObservedWall = now;
    sObservedRate = rate;
    // Capture the actual TLKTimelineView receiving the update — the tick
    // should prefer this over window-walking so dual-timeline / focus
    // changes don't land us on a stale view.
    if ([self_ isKindOfClass:[NSView class]]) {
        sSwizzleCapturedViewWeak = (NSView *)self_;
    }
    os_unfair_lock_unlock(&sObservedLock);

    // appDidLaunch can run before FCP restores the last project. A paused
    // playhead update is the earliest reliable signal that the timeline view
    // and its window are ready, so prepare the reusable display link then.
    if (sOverlayInstalled && !sIsPlaying && !sDisplayLink &&
        [self_ isKindOfClass:[NSView class]]) {
        __weak NSView *weakView = (NSView *)self_;
        dispatch_async(dispatch_get_main_queue(), ^{
            NSView *view = weakView;
            if (sOverlayInstalled && !sIsPlaying && !sDisplayLink && view.window) {
                PO_prepareDisplayLink(view);
            }
        });
    }
}

// ---- Play/pause transitions ----
static void PO_onPlaybackBegan(id source) {
    CFTimeInterval beginEntryWall = CACurrentMediaTime();
    if (sIsPlaying) {
        // Duplicate begin notifications are common for the same player. Do
        // not overwrite cleanup state or pause another scrolling timeline.
        return;
    }
    sIsPlaying = YES;
    sPlaybackSourceWeak = source;
    NSView *view = PO_currentTimelineView();
    if (!view) {
        sIsPlaying = NO;
        sPlaybackSourceWeak = nil;
        return;
    }
    CALayer *marker = PO_findRealPlayheadLayer(view);
    if (!marker) {
        SpliceKit_log(@"[PlayheadOverlay] Native TLKPlayheadMarker not found — leaving FCP unchanged");
        sIsPlaying = NO;
        sPlaybackSourceWeak = nil;
        return;
    }
    sPlaybackTimelineViewWeak = view;
    sNativePlayheadLayerWeak = marker;
    sTrackingDepth = 0;

    static NSUInteger sBeginDiagnostics = 0;
    if (sBeginDiagnostics < 12) {
        @try {
            PO_CMTime diagnosticTime = ((PO_CMTime (*)(id, SEL))PO_STRET)(view, @selector(playheadTime));
            double timeX = NAN;
            PO_xForTime(view, diagnosticTime, &timeX);
            CGPoint modelPosition = marker.position;
            CALayer *presentedLayer = (CALayer *)marker.presentationLayer;
            CGPoint presentedPosition = presentedLayer ? presentedLayer.position : modelPosition;
            SpliceKit_log(@"[PlayheadOverlay] Begin handoff modelX=%.2f presentedX=%.2f "
                          @"timeX=%.2f work=%.2fms",
                          modelPosition.x, presentedPosition.x, timeX,
                          (CACurrentMediaTime() - beginEntryWall) * 1000.0);
            sBeginDiagnostics++;
        } @catch (...) {}
    }

    // Always re-seed observation on playback begin so extrapolation starts
    // from the current-known state, not stale data from a previous session.
    SEL phSel = @selector(playheadTime);
    PO_seedObservationFromView(view);

    // Respect the user's "Continuous Scrolling" preference (the
    // FFScrollDuringPlaybackKey NSUserDefaults toggle). If it's OFF, we
    // should only move the native marker smoothly and let FCP's native
    // edge-tracking handle the scroll (playhead slides right, timeline
    // stays put until the playhead hits the side threshold). If it's ON,
    // we take over the scroll so centering happens smoothly at display
    // refresh instead of FCP's 30Hz step-based centering.
    BOOL userWantsCentered = PO_scrollDuringPlayback(view);

    // Do not touch Apple's scrolling machinery unless the display link that
    // replaces it is actually running. The native marker remains visible in
    // every failure path.
    if (!PO_startDisplayLink(view)) {
        SpliceKit_log(@"[PlayheadOverlay] Could not create display link — leaving FCP unchanged");
        sPlaybackTimelineViewWeak = nil;
        sNativePlayheadLayerWeak = nil;
        sPlaybackSourceWeak = nil;
        sIsPlaying = NO;
        return;
    }

    // Safety gate: only pause Apple's scroll machinery if we can actually
    // drive our own replacement. If locationRangeForTime: or the clip-view
    // lookup fails, leave Apple's scroller running and only animate the
    // native marker — still a visual win, no functional regression.
    BOOL canDriveScroll = NO;
    if (userWantsCentered && [view respondsToSelector:phSel]) {
        PO_CMTime probeTime = ((PO_CMTime (*)(id, SEL))PO_STRET)(view, phSel);
        double probeX = 0.0;
        BOOL gotX = (probeTime.timescale > 0) && PO_xForTime(view, probeTime, &probeX);
        BOOL gotClip = [view.superview isKindOfClass:[NSClipView class]];
        canDriveScroll = gotX && gotClip && isfinite(probeX);
        if (!canDriveScroll) {
            SpliceKit_log(@"[PlayheadOverlay] Safety gate: not pausing Apple scroller "
                          @"(gotX=%d gotClip=%d) — native-marker-only mode",
                          (int)gotX, (int)gotClip);
        }
    }

    // Hand off Apple's auto-scroll *only* when the user has centered-during-
    // playback on AND our safety probe succeeded. The actual pause is deferred
    // to our first valid display-link frame so there is never an uncovered gap
    // at playback start. TLKScrollingTimeline otherwise runs step-based
    // `scrollPlayheadTowardMiddle` on every playhead-time update (30Hz on a 30p
    // project); on a ProMotion display that reads as the timeline hopping
    // sideways a few times per second.
    // When centered is OFF, we want Apple's edge-threshold scroll left
    // intact — the user explicitly chose "playhead slides off to the right
    // until it reaches the edge," and animating the native marker already
    // gives them a smooth playhead.
    sPausedScrollingTimelineWeak = nil;
    sScrollingTimelineWasPaused = NO;
    sPendingCenteredScrollTakeover = userWantsCentered && canDriveScroll;

    // FCP can deliver its begin-playback notification just before FFContext's
    // rate flips from 0 to the requested speed. Refresh once after notification
    // delivery completes so the first display-link callback does not wait for
    // the next project-frame playhead update (up to 42 ms on a 24p timeline).
    __weak NSView *weakView = view;
    dispatch_async(dispatch_get_main_queue(), ^{
        NSView *sessionView = weakView;
        if (!sOverlayInstalled || !sIsPlaying ||
            !sessionView || sPlaybackTimelineViewWeak != sessionView) return;
        PO_seedObservationFromView(sessionView);
    });

}

static void PO_endPlaybackSession(void) {
    sIsPlaying = NO;
    PO_pauseDisplayLink();
    PO_snapNativePlayheadToModel();
    PO_restoreAppleScroller();
    sPlaybackTimelineViewWeak = nil;
    sNativePlayheadLayerWeak = nil;
    sPlaybackSourceWeak = nil;
    sTrackingDepth = 0;
}

static void PO_onPlaybackEnded(id source) {
    if (!sIsPlaying) return;
    id activeSource = sPlaybackSourceWeak;
    if (activeSource && source && activeSource != source) {
        // Ignore a browser/secondary-player end notification while the
        // timeline player that started this session is still active.
        return;
    }
    PO_endPlaybackSession();
}

// ---- Install / remove ----
static BOOL sObserversRegistered = NO;

static void PO_registerObservers(void) {
    if (sObserversRegistered) return;
    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];

    [nc addObserverForName:@"PEPlayerDidBeginPlaybackNotification"
                    object:nil queue:[NSOperationQueue mainQueue]
                usingBlock:^(NSNotification *note) {
        if (sOverlayInstalled) PO_onPlaybackBegan(note.object);
    }];
    [nc addObserverForName:@"PEPlayerDidEndPlaybackNotification"
                    object:nil queue:[NSOperationQueue mainQueue]
                usingBlock:^(NSNotification *note) {
        if (sOverlayInstalled) PO_onPlaybackEnded(note.object);
    }];

    // Suspend our centered-scroll takeover while the user is actively
    // dragging, trimming, zooming, or scrolling this timeline. The native
    // marker continues to animate, but Smooth Scroll no longer fights direct
    // manipulation on NSRunLoopCommonModes.
    [nc addObserverForName:@"TLKEventHandlerDidStartTrackingNotification"
                    object:nil queue:[NSOperationQueue mainQueue]
                usingBlock:^(NSNotification *note) {
        if (!sOverlayInstalled || !sIsPlaying) return;
        id handler = note.object;
        id handlerView = nil;
        @try {
            SEL timelineViewSel = @selector(timelineView);
            SEL viewSel = @selector(view);
            if ([handler respondsToSelector:timelineViewSel])
                handlerView = ((id (*)(id, SEL))objc_msgSend)(handler, timelineViewSel);
            else if ([handler respondsToSelector:viewSel])
                handlerView = ((id (*)(id, SEL))objc_msgSend)(handler, viewSel);
        } @catch (...) {}
        if (handlerView == sPlaybackTimelineViewWeak) sTrackingDepth++;
    }];
    [nc addObserverForName:@"TLKEventHandlerDidStopTrackingNotification"
                    object:nil queue:[NSOperationQueue mainQueue]
                usingBlock:^(NSNotification *note) {
        if (!sOverlayInstalled || !sIsPlaying) return;
        id handler = note.object;
        id handlerView = nil;
        @try {
            SEL timelineViewSel = @selector(timelineView);
            SEL viewSel = @selector(view);
            if ([handler respondsToSelector:timelineViewSel])
                handlerView = ((id (*)(id, SEL))objc_msgSend)(handler, timelineViewSel);
            else if ([handler respondsToSelector:viewSel])
                handlerView = ((id (*)(id, SEL))objc_msgSend)(handler, viewSel);
        } @catch (...) {}
        if (handlerView == sPlaybackTimelineViewWeak && sTrackingDepth > 0) sTrackingDepth--;
    }];
    sObserversRegistered = YES;
}

void SpliceKit_installTimelinePlayheadOverlay(void) {
    if (sOverlayInstalled) return;

    Class tlvCls = objc_getClass("TLKTimelineView");
    if (!tlvCls) {
        SpliceKit_log(@"[PlayheadOverlay] TLKTimelineView not found — skip");
        return;
    }

    SEL sel = @selector(_setPlayheadTime_NoKVO:animate:);
    Method m = class_getInstanceMethod(tlvCls, sel);
    if (!m) {
        SpliceKit_log(@"[PlayheadOverlay] _setPlayheadTime_NoKVO:animate: not found — overlay will not track playback");
        return;
    }
    if (!sOrigSetPlayheadTimeNoKVO) sOrigSetPlayheadTimeNoKVO = method_getImplementation(m);
    method_setImplementation(m, (IMP)SpliceKit_swizzled_setPlayheadTimeNoKVO);
    SpliceKit_log(@"[PlayheadOverlay] Swizzled -[TLKTimelineView _setPlayheadTime_NoKVO:animate:]");

    PO_registerObservers();
    sOverlayInstalled = YES;
    SpliceKit_log(@"[PlayheadOverlay] Installed");

    // Pay the one-time display-link creation cost while FCP is idle whenever
    // a timeline is already available. If a project opens later, first play
    // prepares it and all subsequent starts still reuse it.
    dispatch_async(dispatch_get_main_queue(), ^{
        PO_prepareDisplayLinkWhenTimelineReady(40); // up to 10 seconds
    });
}

void SpliceKit_removeTimelinePlayheadOverlay(void) {
    if (!sOverlayInstalled) return;
    // This must happen before the observer gate is lowered. In particular,
    // restore a TLKScrollingTimeline paused by us if the user disables Smooth
    // Scroll in the middle of playback.
    PO_endPlaybackSession();
    PO_disposeDisplayLink();

    Class tlvCls = objc_getClass("TLKTimelineView");
    if (tlvCls && sOrigSetPlayheadTimeNoKVO) {
        Method m = class_getInstanceMethod(tlvCls, @selector(_setPlayheadTime_NoKVO:animate:));
        if (m) method_setImplementation(m, sOrigSetPlayheadTimeNoKVO);
        // A call already routed to the hook may still need the original.
    }

    sOverlayInstalled = NO;
    SpliceKit_log(@"[PlayheadOverlay] Removed");
}

void SpliceKit_setTimelinePlayheadOverlayEnabled(BOOL enabled) {
    SpliceKit_executeOnMainThread(^{
        [[NSUserDefaults standardUserDefaults] setBool:enabled forKey:kDefTimelinePlayheadOverlay];
        if (enabled) {
            SpliceKit_installTimelinePlayheadOverlay();
        } else {
            SpliceKit_removeTimelinePlayheadOverlay();
        }
    });
}

BOOL SpliceKit_isTimelinePlayheadOverlayEnabled(void) {
    NSNumber *n = [[NSUserDefaults standardUserDefaults]
                   objectForKey:kDefTimelinePlayheadOverlay];
    return n ? [n boolValue] : NO;
}
