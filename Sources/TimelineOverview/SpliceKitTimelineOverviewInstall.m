//
//  SpliceKitTimelineOverviewInstall.m
//  Reads sequence information and manages the timeline overview panel. Positions
//  the floating child panel over the timeline scroll view, following the
//  SpliceKitSectionsBar installation pattern.
//

#import "SpliceKitTimelineOverviewInternal.h"

static const CGFloat kOverviewBarTopInset = 28.0;  // leave room for FCP's ruler ticks

static NSString *const kOverviewDefaultsKey = @"SpliceKitTimelineOverviewBarEnabled";

#pragma mark - Collection / Sequence Helpers

// Sequence -> primaryObject (FFAnchoredCollection). This is the tree the
// ImageCreation renderer walks to produce the miniature.
id OV_currentCollection(void) {
    id tm = SpliceKit_getActiveTimelineModule();
    if (!tm) return nil;
    SEL seqSel = NSSelectorFromString(@"sequence");
    if (![tm respondsToSelector:seqSel]) return nil;
    id sequence = ((id (*)(id, SEL))objc_msgSend)(tm, seqSel);
    if (!sequence) return nil;
    SEL poSel = NSSelectorFromString(@"primaryObject");
    if (![sequence respondsToSelector:poSel]) return sequence; // fallback
    id collection = ((id (*)(id, SEL))objc_msgSend)(sequence, poSel);
    return collection ?: sequence;
}

static id OV_currentSequence(void) {
    id tm = SpliceKit_getActiveTimelineModule();
    if (!tm) return nil;
    SEL seqSel = NSSelectorFromString(@"sequence");
    if (![tm respondsToSelector:seqSel]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(tm, seqSel);
}

double OV_sequenceDurationSeconds(void) {
    // FFAnchoredSequence itself does not implement `duration`, but its
    // primaryObject (an FFAnchoredCollection -> FFAnchoredObject) does.
    // Fall back to summing contained-item durations if even that is missing.
    id collection = OV_currentCollection();
    if (!collection) return 0.0;

    SEL durSel = NSSelectorFromString(@"duration");
    if ([collection respondsToSelector:durSel]) {
        OV_CMTime d = ((OV_CMTime (*)(id, SEL))OV_STRET)(collection, durSel);
        if (d.timescale > 0) {
            double secs = (double)d.value / (double)d.timescale;
            if (secs > 0) return secs;
        }
    }

    SEL ciSel = NSSelectorFromString(@"containedItems");
    if (![collection respondsToSelector:ciSel]) return 0.0;
    id items = ((id (*)(id, SEL))objc_msgSend)(collection, ciSel);
    if (![items isKindOfClass:[NSArray class]]) return 0.0;
    int64_t totalValue = 0;
    int32_t totalTs = 0;
    for (id item in (NSArray *)items) {
        if (![item respondsToSelector:durSel]) continue;
        OV_CMTime cd = ((OV_CMTime (*)(id, SEL))OV_STRET)(item, durSel);
        if (cd.timescale <= 0) continue;
        if (totalTs == 0) totalTs = cd.timescale;
        if (cd.timescale == totalTs) totalValue += cd.value;
        else totalValue += cd.value * totalTs / cd.timescale;
    }
    if (totalTs <= 0) return 0.0;
    return (double)totalValue / (double)totalTs;
}

double OV_playheadSeconds(void) {
    id tm = SpliceKit_getActiveTimelineModule();
    if (!tm) return 0.0;
    SEL phSel = NSSelectorFromString(@"playheadTime");
    if (![tm respondsToSelector:phSel]) return 0.0;
    OV_CMTime t = ((OV_CMTime (*)(id, SEL))OV_STRET)(tm, phSel);
    if (t.timescale <= 0) return 0.0;
    return (double)t.value / (double)t.timescale;
}

int32_t OV_sequenceTimescale(void) {
    id seq = OV_currentSequence();
    if (!seq) return 24000;
    SEL fdSel = NSSelectorFromString(@"frameDuration");
    if (![seq respondsToSelector:fdSel]) return 24000;
    OV_CMTime fd = ((OV_CMTime (*)(id, SEL))OV_STRET)(seq, fdSel);
    return fd.timescale > 0 ? fd.timescale : 24000;
}

#pragma mark - Installation
static BOOL      sOverviewBarInstalled = NO;
static NSPanel  *sOverviewPanel = nil;

// Block-observer tokens. NSNotificationCenter's block API returns an opaque
// observer object that's the ONLY way to remove the registration — passing
// `bar` to -removeObserver: doesn't unregister these at all. We collect them
// here so uninstall actually takes effect and so re-enable after an off/on
// cycle doesn't double-register.
static NSMutableArray<id> *sOverviewObserverTokens = nil;
static NSUInteger sOverviewObserverGeneration;

static void OV_addObserver(NSString *name, id object, void (^block)(NSNotification *)) {
    if (!sOverviewObserverTokens) sOverviewObserverTokens = [NSMutableArray array];
    NSUInteger generation = sOverviewObserverGeneration;
    id token = [[NSNotificationCenter defaultCenter] addObserverForName:name
                                                                 object:object
                                                                  queue:nil
                                                             usingBlock:^(NSNotification *note) {
        if ([NSThread isMainThread]) {
            if (generation == sOverviewObserverGeneration) block(note);
        } else {
            // FCP can post while holding the lock that a main-thread refresh needs.
            SpliceKit_executeOnMainThreadAsync(^{
                if (generation == sOverviewObserverGeneration) block(note);
            });
        }
    }];
    if (token) [sOverviewObserverTokens addObject:token];
}

static void OV_removeAllObservers(void) {
    ++sOverviewObserverGeneration;
    if (!sOverviewObserverTokens) return;
    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    for (id token in sOverviewObserverTokens) {
        [nc removeObserver:token];
    }
    [sOverviewObserverTokens removeAllObjects];
}

static BOOL OV_findTimelineViews(NSView *view,
                                 NSInteger depth,
                                 NSView **timelineViewOut,
                                 NSClipView **clipViewOut,
                                 NSView **scrollViewOut) {
    if (!view || depth > 20) return NO;
    NSString *cn = NSStringFromClass([view class]);
    if ([cn isEqualToString:@"FFProTimelineView"]) {
        if (timelineViewOut) *timelineViewOut = view;
        if ([view.superview isKindOfClass:[NSClipView class]]) {
            NSClipView *clip = (NSClipView *)view.superview;
            if (clipViewOut) *clipViewOut = clip;
            if (scrollViewOut) *scrollViewOut = clip.superview;
        }
        return YES;
    }
    for (NSView *sub in view.subviews) {
        if (OV_findTimelineViews(sub, depth + 1, timelineViewOut, clipViewOut, scrollViewOut)) {
            return YES;
        }
    }
    return NO;
}

static void OV_repositionPanel(void) {
    if (!sOverviewPanel || !sOverviewBarInstalled) return;
    NSWindow *parent = nil;
    for (NSWindow *w in [NSApp windows]) {
        if ([NSStringFromClass([w class]) containsString:@"PEWindow"]) {
            parent = w;
            break;
        }
    }
    if (!parent) return;
    NSClipView *clip = nil;
    NSView *scroll = nil;
    OV_findTimelineViews(parent.contentView, 0, NULL, &clip, &scroll);
    if (!clip) return;
    // Use the scroll view's wrapper (the NSView the split view sizes to) for
    // X/width — the LKScrollView is 3px wider than its allotted area.
    NSView *widthRef = (scroll && scroll.superview) ? scroll.superview : (NSView *)clip;
    NSRect widthScreen = [widthRef convertRect:widthRef.bounds toView:nil];
    widthScreen = [parent convertRectToScreen:widthScreen];
    NSRect clipScreen = [clip convertRect:clip.bounds toView:nil];
    clipScreen = [parent convertRectToScreen:clipScreen];
    NSRect panelFrame = NSMakeRect(
        widthScreen.origin.x,
        clipScreen.origin.y + clipScreen.size.height - kOverviewBarHeight - kOverviewBarTopInset,
        widthScreen.size.width,
        kOverviewBarHeight
    );
    [sOverviewPanel setFrame:panelFrame display:YES];
}

// Edits, scrub, and playback are all driven by FCP's own notifications — no
// polling. Coalesce multiple edit notifications within a single run-loop turn
// into a single re-render via NSObject's performSelector mechanism.
static void OV_scheduleRerender(void) {
    SpliceKitTimelineOverviewView *v = [SpliceKitTimelineOverviewView shared];
    [NSObject cancelPreviousPerformRequestsWithTarget:v
                                             selector:@selector(invalidateImageCacheAndRerender)
                                               object:nil];
    [v performSelector:@selector(invalidateImageCacheAndRerender)
            withObject:nil
            afterDelay:0.0
               inModes:@[NSRunLoopCommonModes]];
}

static int sOverviewInstallRetries = 0;

void SpliceKit_installTimelineOverviewBar(void) {
    if (sOverviewBarInstalled) return;

    SpliceKit_executeOnMainThread(^{
        NSWindow *parent = nil;
        for (NSWindow *w in [NSApp windows]) {
            if ([NSStringFromClass([w class]) containsString:@"PEWindow"]) {
                parent = w;
                break;
            }
        }
        if (!parent) {
            // PEWindow may not exist yet during app-launch auto-install.
            // Retry for ~15 seconds before giving up.
            if (sOverviewInstallRetries < 30
                && SpliceKit_isTimelineOverviewBarEnabled()) {
                sOverviewInstallRetries++;
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                             (int64_t)(0.5 * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{
                    SpliceKit_installTimelineOverviewBar();
                });
            } else {
                SpliceKit_log(@"[Overview] PEWindow not found — giving up after %d retries",
                              sOverviewInstallRetries);
            }
            return;
        }
        sOverviewInstallRetries = 0;

        NSView *timelineView = nil;
        NSClipView *clipView = nil;
        NSView *scrollView = nil;
        OV_findTimelineViews(parent.contentView, 0, &timelineView, &clipView, &scrollView);
        if (!timelineView || !scrollView) {
            SpliceKit_log(@"[Overview] FFProTimelineView not found — cannot install");
            return;
        }

        SpliceKitTimelineOverviewView *bar = [SpliceKitTimelineOverviewView shared];
        bar.fcpTimelineView = timelineView;
        bar.fcpClipView = clipView;

        NSView *widthRef = scrollView.superview ?: (NSView *)clipView;
        NSRect widthScreen = [widthRef convertRect:widthRef.bounds toView:nil];
        widthScreen = [parent convertRectToScreen:widthScreen];
        NSRect clipScreen = [clipView convertRect:clipView.bounds toView:nil];
        clipScreen = [parent convertRectToScreen:clipScreen];
        NSRect panelFrame = NSMakeRect(
            widthScreen.origin.x,
            clipScreen.origin.y + clipScreen.size.height - kOverviewBarHeight - kOverviewBarTopInset,
            widthScreen.size.width,
            kOverviewBarHeight
        );

        sOverviewPanel = [[NSPanel alloc] initWithContentRect:panelFrame
                                                    styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                                                      backing:NSBackingStoreBuffered
                                                        defer:NO];
        sOverviewPanel.level = NSNormalWindowLevel;
        sOverviewPanel.backgroundColor = [NSColor clearColor];
        sOverviewPanel.opaque = NO;
        sOverviewPanel.hasShadow = NO;
        sOverviewPanel.ignoresMouseEvents = NO;
        sOverviewPanel.acceptsMouseMovedEvents = YES;
        sOverviewPanel.floatingPanel = YES;
        sOverviewPanel.becomesKeyOnlyIfNeeded = YES;
        sOverviewPanel.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces |
                                            NSWindowCollectionBehaviorTransient;

        if (bar.superview) [bar removeFromSuperview];
        bar.frame = NSMakeRect(0, 0, panelFrame.size.width, kOverviewBarHeight);
        bar.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        // Clear any debug background
        bar.wantsLayer = YES;
        bar.layer.backgroundColor = [NSColor clearColor].CGColor;
        sOverviewPanel.contentView = bar;

        [parent addChildWindow:sOverviewPanel ordered:NSWindowAbove];
        [sOverviewPanel orderFront:nil];

        [bar scheduleInitialRerender];

        // ── Playback state → CADisplayLink ─────────────────────────────────
        // These notifications tell us exactly when playback starts and stops.
        // We run the display link only between them, matching FCP's own
        // playhead-redraw cadence (60Hz or 120Hz ProMotion) with zero CPU
        // when idle.
        OV_addObserver(@"PEPlayerDidBeginPlaybackNotification", nil, ^(NSNotification *n) {
            [[SpliceKitTimelineOverviewView shared] setPlaying:YES];
        });
        OV_addObserver(@"PEPlayerDidEndPlaybackNotification", nil, ^(NSNotification *n) {
            [[SpliceKitTimelineOverviewView shared] setPlaying:NO];
        });

        // ── Playhead scrub / step (not playback) → one-shot setNeedsDisplay ─
        OV_addObserver(@"TLKPlayheadViewFrameDidChangeNotification", nil, ^(NSNotification *n) {
            [[SpliceKitTimelineOverviewView shared] setNeedsDisplay:YES];
        });

        // ── Timeline content edits → invalidate image + rerender ───────────
        // FFSequenceEditedNotification fires for every mutation of the spine
        // (blade, insert, delete, move, ripple, etc). Coalesced so a compound
        // edit results in a single re-render.
        OV_addObserver(@"FFSequenceEditedNotification", nil, ^(NSNotification *n) {
            OV_scheduleRerender();
        });
        OV_addObserver(@"FFSequenceRangesChangedNotification", nil, ^(NSNotification *n) {
            OV_scheduleRerender();
        });
        OV_addObserver(@"FFEffectsChangedNotification", nil, ^(NSNotification *n) {
            OV_scheduleRerender();
        });

        // ── Project / sequence becoming active → render the miniature ──────
        // These fire when a project is opened, or when the active sequence is
        // swapped (e.g. opening a compound clip). Without listening for them
        // the bar stays blank until the user touches something that triggers
        // an edit or scroll notification.
        OV_addObserver(@"activeRootItemDidChange", nil, ^(NSNotification *n) {
            OV_scheduleRerender();
        });
        OV_addObserver(@"PEActivePlayerModuleDidChangeNotification", nil, ^(NSNotification *n) {
            OV_scheduleRerender();
        });
        OV_addObserver(@"FFTimelineIndexDidReloadArrangedItemsNotification", nil, ^(NSNotification *n) {
            OV_scheduleRerender();
        });

        // Seed the initial playback state in case playback is already active.
        id tm = SpliceKit_getActiveTimelineModule();
        if (tm) {
            SEL isPlayingSel = NSSelectorFromString(@"isPlaying");
            if ([tm respondsToSelector:isPlayingSel]) {
                BOOL playing = ((BOOL (*)(id, SEL))objc_msgSend)(tm, isPlayingSel);
                [bar setPlaying:playing];
            }
        }

        // Re-render on scroll/zoom so the visible-region rectangle stays accurate
        OV_addObserver(NSViewBoundsDidChangeNotification, clipView, ^(NSNotification *n) {
            [[SpliceKitTimelineOverviewView shared] setNeedsDisplay:YES];
        });
        clipView.postsBoundsChangedNotifications = YES;
        OV_addObserver(NSViewFrameDidChangeNotification, timelineView, ^(NSNotification *n) {
            // Zoom change -> visible region width changes
            [[SpliceKitTimelineOverviewView shared] setNeedsDisplay:YES];
        });

        // Reposition when the timeline scroll view's frame changes (e.g. the
        // user opens/closes a sidebar, the inspector, or drags a split view).
        // This is independent of window resize — the containing splitter moves
        // without the window changing size.
        scrollView.postsFrameChangedNotifications = YES;
        clipView.postsFrameChangedNotifications = YES;
        NSView *widthRefObserve = scrollView.superview;
        if (widthRefObserve) widthRefObserve.postsFrameChangedNotifications = YES;
        OV_addObserver(NSViewFrameDidChangeNotification, scrollView, ^(NSNotification *n) {
            OV_repositionPanel();
            OV_scheduleRerender();
        });
        OV_addObserver(NSViewFrameDidChangeNotification, clipView, ^(NSNotification *n) {
            OV_repositionPanel();
            OV_scheduleRerender();
        });
        if (widthRefObserve) {
            OV_addObserver(NSViewFrameDidChangeNotification, widthRefObserve, ^(NSNotification *n) {
                OV_repositionPanel();
                OV_scheduleRerender();
            });
        }

        // Reposition on window move/resize
        OV_addObserver(NSWindowDidResizeNotification, parent, ^(NSNotification *n) {
            OV_repositionPanel();
            OV_scheduleRerender();
        });
        OV_addObserver(NSWindowDidMoveNotification, parent, ^(NSNotification *n) {
            OV_repositionPanel();
        });

        sOverviewBarInstalled = YES;
        SpliceKit_log(@"[Overview] Timeline overview bar installed at %@",
                      NSStringFromRect(panelFrame));
    });
}

void SpliceKit_uninstallTimelineOverviewBar(void) {
    if (!sOverviewBarInstalled) return;
    SpliceKit_executeOnMainThread(^{
        SpliceKitTimelineOverviewView *bar = [SpliceKitTimelineOverviewView shared];
        [bar setPlaying:NO];
        [bar stopDisplayLink];
        [NSObject cancelPreviousPerformRequestsWithTarget:bar];
        // The block-based observers were registered under opaque tokens, not
        // under `bar`. -removeObserver:bar only covers any direct-target
        // registrations (there aren't any here). Tear down the tokens.
        OV_removeAllObservers();
        [[NSNotificationCenter defaultCenter] removeObserver:bar];
        if (sOverviewPanel) {
            [sOverviewPanel.parentWindow removeChildWindow:sOverviewPanel];
            [sOverviewPanel orderOut:nil];
            sOverviewPanel = nil;
        }
        sOverviewBarInstalled = NO;
        SpliceKit_log(@"[Overview] Timeline overview bar uninstalled");
    });
}

BOOL SpliceKit_isTimelineOverviewBarEnabled(void) {
    NSNumber *v = [[NSUserDefaults standardUserDefaults] objectForKey:kOverviewDefaultsKey];
    return v ? [v boolValue] : NO;
}

void SpliceKit_setTimelineOverviewBarEnabled(BOOL enabled) {
    [[NSUserDefaults standardUserDefaults] setBool:enabled forKey:kOverviewDefaultsKey];
    if (enabled) {
        SpliceKit_installTimelineOverviewBar();
    } else {
        SpliceKit_uninstallTimelineOverviewBar();
    }
}
