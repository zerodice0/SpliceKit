//
//  SpliceKitTimelinePlayheadOverlayDisplayLink.m
//  Animates the native playhead and manages centered scrolling on display-link ticks.
//

#import "SpliceKitTimelinePlayheadOverlayInternal.h"

// TLKTimelineView.locationRangeForTime: returns _TLKRange { double location; double length; }
typedef struct {
    double location;
    double length;
} PO_TLKRange;

CADisplayLink *sDisplayLink = nil;
static __weak NSWindow *sDisplayLinkWindowWeak = nil;

// When we pause Apple's TLKScrollingTimeline during playback to stop its
// 30Hz step-based auto-scroll from fighting our 120Hz smooth scroll, we
// need to remember which scrollingTimeline we paused and its prior state
// so we can restore on playback end.
__weak id sPausedScrollingTimelineWeak = nil;
BOOL      sScrollingTimelineWasPaused = NO;

// Keep Apple's normal scrolling alive until our first valid display-link
// frame is ready. Pausing it in the begin-playback notification can expose a
// short frozen beat if FCP's main thread is busy before the first callback.
BOOL      sPendingCenteredScrollTakeover = NO;
static CFTimeInterval sDisplayLinkResumeWall = 0.0;
static BOOL sAwaitingFirstDisplayLinkTick = NO;

// Try a few ivar names Apple has used for the playhead layer on TLKTimelineView.
CALayer *PO_findRealPlayheadLayer(NSView *timelineView) {
    if (!timelineView) return nil;
    NSArray *keys = @[@"playheadMarker", @"_playheadMarker", @"playhead",
                      @"_playhead", @"playheadLayer", @"_playheadLayer"];
    for (NSString *key in keys) {
        @try {
            id v = [timelineView valueForKey:key];
            if ([v isKindOfClass:[CALayer class]]) {
                return v;
            }
        } @catch (NSException *e) {
            // valueForKey: is strict — swallow and continue
        }
    }
    return nil;
}

// Convert an extrapolated CMTime to an x coordinate in the timeline view's
// own coordinate space, via -[TLKTimelineView locationRangeForTime:].
BOOL PO_xForTime(NSView *timelineView, PO_CMTime t, double *outX) {
    if (!timelineView || !outX) return NO;
    SEL sel = @selector(locationRangeForTime:);
    if (![timelineView respondsToSelector:sel]) return NO;
    PO_TLKRange range = {0};
    @try {
        range = ((PO_TLKRange (*)(id, SEL, PO_CMTime))objc_msgSend)(timelineView, sel, t);
    } @catch (NSException *e) {
        return NO;
    }
    *outX = range.location;
    return YES;
}

// ---- Native marker positioning ----
static void PO_setNativePlayheadX(CALayer *marker, double x) {
    if (!marker || !isfinite(x)) return;
    CGPoint p = marker.position;
    if (fabs(p.x - x) < 0.01) return;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    marker.position = CGPointMake((CGFloat)x, p.y);
    [CATransaction commit];
}

void PO_restoreAppleScroller(void) {
    sPendingCenteredScrollTakeover = NO;
    id paused = sPausedScrollingTimelineWeak;
    if (paused) {
        @try {
            SEL pausedSet = NSSelectorFromString(@"setPaused:");
            if ([paused respondsToSelector:pausedSet]) {
                ((void (*)(id, SEL, BOOL))objc_msgSend)(paused, pausedSet,
                                                        sScrollingTimelineWasPaused);
            }
        } @catch (...) {}
    }
    sPausedScrollingTimelineWeak = nil;
    sScrollingTimelineWasPaused = NO;
}

static void PO_activateCenteredScrollTakeover(NSView *view) {
    if (!sPendingCenteredScrollTakeover || !view || sTrackingDepth != 0) return;
    // Consume the pending handoff before calling private code so an exception
    // cannot make every subsequent display tick retry it.
    sPendingCenteredScrollTakeover = NO;
    @try {
        SEL stSel = NSSelectorFromString(@"scrollingTimeline");
        id scrollingTimeline = [view respondsToSelector:stSel]
            ? ((id (*)(id, SEL))objc_msgSend)(view, stSel) : nil;
        if (!scrollingTimeline) return;

        SEL pausedGet = NSSelectorFromString(@"paused");
        SEL pausedSet = NSSelectorFromString(@"setPaused:");
        if ([scrollingTimeline respondsToSelector:pausedGet]) {
            sScrollingTimelineWasPaused =
                ((BOOL (*)(id, SEL))objc_msgSend)(scrollingTimeline, pausedGet);
        }
        if ([scrollingTimeline respondsToSelector:pausedSet]) {
            ((void (*)(id, SEL, BOOL))objc_msgSend)(scrollingTimeline, pausedSet, YES);
            sPausedScrollingTimelineWeak = scrollingTimeline;
            SpliceKit_log(@"[PlayheadOverlay] First smooth frame ready; paused "
                          @"TLKScrollingTimeline (centered-playback mode)");
        }
    } @catch (...) {}
}

void PO_snapNativePlayheadToModel(void) {
    NSView *view = sPlaybackTimelineViewWeak;
    CALayer *marker = sNativePlayheadLayerWeak;
    if (!view || !marker) return;
    SEL phSel = @selector(playheadTime);
    if (![view respondsToSelector:phSel]) return;
    @try {
        PO_CMTime t = ((PO_CMTime (*)(id, SEL))PO_STRET)(view, phSel);
        double x = 0.0;
        if (t.timescale > 0 && PO_xForTime(view, t, &x)) {
            PO_setNativePlayheadX(marker, x);
        }
    } @catch (...) {}
}

// ---- Display link tick ----
@interface SpliceKitPlayheadOverlayTarget : NSObject
@end

// Reads the user's "Continuous Scrolling" preference — the toggle that
// controls whether the timeline scrolls to keep the playhead centered
// during playback, or whether the playhead slides off to the right.
//
// This lives on TLKTimelineView as -scrollDuringPlayback (backed by the
// FFScrollDuringPlaybackKey NSUserDefaults key, wired from
// -[FFAnchoredTimelineModule updateTimelineScrollDuringPlaybackToMatchUserDefaults]).
//
// IMPORTANT: we deliberately do NOT use `keepsPlayheadCenteredDuringPlayback`
// here. That one looks like the right property by name, but it's a computed
// value driven by playback rate — it's NO at normal rate=1.0 and only
// flips YES during fast-forward / rewind. Using it as a gate made Smooth
// Scroll silently skip the 120Hz centered path for every normal playback.
BOOL PO_scrollDuringPlayback(id timelineView) {
    if (!timelineView) return NO;
    @try {
        SEL sel = NSSelectorFromString(@"scrollDuringPlayback");
        if (![timelineView respondsToSelector:sel]) return NO;
        return ((BOOL (*)(id, SEL))objc_msgSend)(timelineView, sel);
    } @catch (...) {}
    return NO;
}

@implementation SpliceKitPlayheadOverlayTarget

- (void)tick:(CADisplayLink *)link {
    NSView *view = sPlaybackTimelineViewWeak;
    CALayer *marker = sNativePlayheadLayerWeak;
    if (!view || !view.window || !marker || !marker.superlayer) {
        // Timeline teardown or a project/window switch: fail back to Apple's
        // normal scroller immediately instead of calling into a stale view.
        PO_restoreAppleScroller();
        sDisplayLink.paused = YES;
        return;
    }

    os_unfair_lock_lock(&sObservedLock);
    PO_CMTime base = sObservedTime;
    CFTimeInterval baseWall = sObservedWall;
    double rate = sObservedRate;
    os_unfair_lock_unlock(&sObservedLock);

    // If nothing has been observed yet, we have no reference — skip this tick.
    if (base.timescale <= 0 || baseWall <= 0.0) return;

    // Skip when paused: tick only needs to extrapolate during active playback,
    // and if we've gone idle the cached view may be mid-teardown. APPLE-MACOS-P
    // shows EXC_BAD_ACCESS deep inside locationRangeForTime: when this fires
    // against a view whose internals were freed.
    if (rate == 0.0) return;

    // Stale observation: if we haven't seen a setPlayheadTime in a while, the
    // cached view may have been replaced (sequence change, dual-timeline
    // toggle). Bail out and wait for a fresh observation rather than calling
    // into a possibly-dead view.
    CFTimeInterval elapsed = CACurrentMediaTime() - baseWall;
    if (elapsed > 1.0) {
        PO_restoreAppleScroller();
        sDisplayLink.paused = YES;
        return;
    }

    // Extrapolate forward: t_now = base + (now - baseWall) * rate
    double extraSecs = elapsed * rate;
    PO_CMTime extrapolated = base;
    int64_t addValue = (int64_t)llround(extraSecs * (double)base.timescale);
    extrapolated.value += addValue;

    double x = 0.0;
    if (!PO_xForTime(view, extrapolated, &x) || !isfinite(x)) {
        // If the private mapping API becomes temporarily unavailable, native
        // playhead updates still work. Restore Apple's scrolling so failure of
        // the enhancement cannot freeze continuous scrolling.
        PO_restoreAppleScroller();
        sDisplayLink.paused = YES;
        return;
    }

    // Make the handoff only after a callback has a non-zero playback rate and
    // a valid timeline coordinate. Until this exact point Apple's native
    // scroller remains authoritative, so a delayed first callback cannot
    // present as a frozen playhead/timeline hitch.
    if (sAwaitingFirstDisplayLinkTick) {
        sAwaitingFirstDisplayLinkTick = NO;
        static NSUInteger sLoggedStartDelays = 0;
        if (sLoggedStartDelays < 12 && sDisplayLinkResumeWall > 0.0) {
            double delayMs = (CACurrentMediaTime() - sDisplayLinkResumeWall) * 1000.0;
            SpliceKit_log(@"[PlayheadOverlay] First active display tick %.1f ms after resume", delayMs);
            sLoggedStartDelays++;
        }
    }
    PO_activateCenteredScrollTakeover(view);

    // ── Smooth centered-scroll path ──────────────────────────────────────
    // During Perf Mode playback (when the safety gate accepted), Apple's
    // TLKScrollingTimeline is paused and our tick is authoritative. Drive
    // the scroll directly on the clip view — that's what Apple's own
    // scrollPoint: ultimately does, minus any guards in
    // -[TLKTimelineView scrollTimelineToPoint:] that can short-circuit
    // when the tlkViewFlags re-entrancy bit happens to be set.
    BOOL drivingScroll = (sPausedScrollingTimelineWeak != nil && sTrackingDepth == 0);
    NSRect vrect = NSZeroRect;
    if (drivingScroll) {
        @try {
            vrect = [view visibleRect];
        } @catch (...) {}
    }

    if (drivingScroll && vrect.size.width > 0.0) {
        CGFloat halfWidth = vrect.size.width * 0.5;
        CGFloat targetOriginX = x - halfWidth;

        // Clamp to content bounds so we never ask for a negative or
        // beyond-end origin (scrollPoint quietly does this too, but doing
        // it up front also gives us an accurate comparison to decide
        // whether we need to scroll at all).
        CGFloat contentWidth = view.bounds.size.width;
        CGFloat maxOriginX = MAX(0.0, contentWidth - vrect.size.width);
        if (targetOriginX < 0.0) targetOriginX = 0.0;
        if (targetOriginX > maxOriginX) targetOriginX = maxOriginX;

        if (fabs(vrect.origin.x - targetOriginX) > 0.25) {
            NSView *docSuper = view.superview;
            NSClipView *clipView = [docSuper isKindOfClass:[NSClipView class]]
                ? (NSClipView *)docSuper : nil;
            NSPoint newOrigin = NSMakePoint(targetOriginX, vrect.origin.y);

            [CATransaction begin];
            [CATransaction setDisableActions:YES];
            if (clipView) {
                // Low-level path: move the clip view's bounds origin and
                // reflect to the scroll view. Bypasses Apple's
                // scrollTimelineToPoint: reentrancy guard.
                [clipView setBoundsOrigin:newOrigin];
                [clipView.enclosingScrollView reflectScrolledClipView:clipView];
                // Update vrect so the center-pin math below uses the new origin.
                vrect.origin.x = targetOriginX;
            } else {
                // Fallback: standard scrollPoint on the timeline view.
                [view scrollPoint:newOrigin];
                vrect.origin.x = targetOriginX;
            }
            [CATransaction commit];

            // Diagnostic: log the first few ticks so we can verify the
            // scroll is actually moving. Throttle so we don't flood the log.
            static int sLogged = 0;
            if (sLogged < 5) {
                SpliceKit_log(@"[PlayheadOverlay] tick x=%.1f vrect.origin.x=%.1f → %.1f "
                              @"clipView=%@ contentW=%.0f viewportW=%.0f",
                              x, vrect.origin.x, targetOriginX,
                              clipView ? @"yes" : @"no",
                              contentWidth, vrect.size.width);
                sLogged++;
            }
        }

        // The marker stays in content coordinates. When scrolling succeeds,
        // x naturally appears at screen center; near the content boundaries it
        // remains at the truthful, unclamped playhead location.
    }

    PO_setNativePlayheadX(marker, x);
}

@end

static SpliceKitPlayheadOverlayTarget *sDisplayLinkTarget = nil;

void PO_disposeDisplayLink(void) {
    [sDisplayLink invalidate];
    sDisplayLink = nil;
    sDisplayLinkWindowWeak = nil;
}

BOOL PO_prepareDisplayLink(NSView *timelineView) {
    NSWindow *window = timelineView.window;
    if (sDisplayLink && (!sDisplayLinkWindowWeak || sDisplayLinkWindowWeak == window)) {
        return YES;
    }
    if (sDisplayLink) PO_disposeDisplayLink();
    if (!sDisplayLinkTarget) sDisplayLinkTarget = [[SpliceKitPlayheadOverlayTarget alloc] init];

    CADisplayLink *link = nil;
    if ([window respondsToSelector:@selector(displayLinkWithTarget:selector:)]) {
        link = [window displayLinkWithTarget:sDisplayLinkTarget
                                    selector:@selector(tick:)];
    }
    if (!link) {
        link = [NSScreen.mainScreen displayLinkWithTarget:sDisplayLinkTarget
                                                 selector:@selector(tick:)];
    }
    if (!link) return NO;
    // Creating and registering a window display link can take several frames.
    // Keep one prepared across playback sessions and only toggle its paused
    // state so hitting Play has no recurring setup cost.
    link.paused = YES;
    [link addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
    sDisplayLink = link;
    sDisplayLinkWindowWeak = window;
    SpliceKit_log(@"[PlayheadOverlay] Prepared reusable display link");
    return YES;
}

BOOL PO_startDisplayLink(NSView *timelineView) {
    if (!PO_prepareDisplayLink(timelineView)) return NO;
    sDisplayLinkResumeWall = CACurrentMediaTime();
    sAwaitingFirstDisplayLinkTick = YES;
    sDisplayLink.paused = NO;
    return YES;
}

void PO_pauseDisplayLink(void) {
    sDisplayLink.paused = YES;
    sAwaitingFirstDisplayLinkTick = NO;
}

void PO_prepareDisplayLinkWhenTimelineReady(NSUInteger attemptsRemaining) {
    if (!sOverlayInstalled || sDisplayLink || attemptsRemaining == 0) return;
    NSView *view = PO_currentTimelineView();
    if (view && PO_prepareDisplayLink(view)) return;

    // FCP restores the active project several seconds after SpliceKit's launch
    // callback. Retry quietly while idle so even the first press of Play gets
    // the already-registered display link instead of paying its setup cost.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        PO_prepareDisplayLinkWhenTimelineReady(attemptsRemaining - 1);
    });
}
