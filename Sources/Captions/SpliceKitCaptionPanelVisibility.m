//
//  SpliceKitCaptionPanelVisibility.m
//  Shows and hides the caption panel and schedules automatic restoration.
//

#import "SpliceKitCaptionPanelInternal.h"

static BOOL SpliceKitCaption_tryRepair(SpliceKitCaptionPanel *panel) {
    @try {
        return [panel repairPersistedCaptionsOnCurrentSequenceIfNeeded];
    } @catch (NSException *e) {
        SpliceKit_log(@"[Captions] Could not restore caption titles: %@", e.reason);
        return NO;
    }
}

@implementation SpliceKitCaptionPanel (Visibility)

#pragma mark - Panel Visibility
- (void)showPanel {
    if (![NSThread isMainThread]) {
        SpliceKit_executeOnMainThread(^{
            [self showPanel];
        });
        return;
    }

    [self setupPanelIfNeeded];
    [self restorePersistedStateForCurrentSequenceIfNeeded];
    [self.panel makeKeyAndOrderFront:nil];

    // Motion title channels are not always ready at the first open tick after
    // relaunch, so repair after the panel is visible and the project is active.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (self.panel.isVisible) {
            SpliceKitCaption_tryRepair(self);
        }
    });
}

- (void)hidePanel {
    if (![NSThread isMainThread]) {
        SpliceKit_executeOnMainThread(^{
            [self hidePanel];
        });
        return;
    }

    [self.panel orderOut:nil];
}

- (BOOL)isVisible {
    return self.panel && self.panel.isVisible;
}

- (void)enableAutomaticRestore {
    if (![NSThread isMainThread]) {
        SpliceKit_executeOnMainThread(^{
            [self enableAutomaticRestore];
        });
        return;
    }

    if (!self.automaticRestoreObserver) {
        __weak typeof(self) weakSelf = self;
        NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
        void (^schedule)(NSNotification *) = ^(__unused NSNotification *note) {
            [weakSelf scheduleAutomaticRestoreAttemptsWithInitialDelay:0.15];
        };
        self.automaticRestoreObserver = [center addObserverForName:NSWindowDidBecomeMainNotification
            object:nil queue:[NSOperationQueue mainQueue] usingBlock:schedule];
        // A late project open can replace a sequence with no saved captions in
        // the same window, after that sequence's retry burst has stopped.
        self.automaticSequenceRestoreObserver = [center addObserverForName:@"FFTimelineEditorDidLoadSequenceNotification"
            object:nil queue:[NSOperationQueue mainQueue] usingBlock:schedule];
    }

    // Always kick off a restore attempt on enable so captions repair even if
    // the current window became main before the observer was attached.
    [self scheduleAutomaticRestoreAttemptsWithInitialDelay:0.6];
}

- (void)scheduleAutomaticRestoreAttempt:(NSUInteger)attempt
                               starting:(dispatch_time_t)start
                             generation:(NSUInteger)generation {
    static const NSTimeInterval offsets[] = {0.0, 0.35, 0.9, 1.8, 3.5, 6.0, 10.0};
    if (attempt >= sizeof(offsets) / sizeof(offsets[0])) return;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(start, (int64_t)(offsets[attempt] * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) self = weakSelf;
        if (!self || self.automaticRestoreGeneration != generation) return;
        if (SpliceKitCaption_tryRepair(self) &&
            self.automaticRestoreGeneration == generation) {
            [self scheduleAutomaticRestoreAttempt:attempt + 1 starting:start generation:generation];
        }
    });
}

- (void)scheduleAutomaticRestoreAttemptsWithInitialDelay:(NSTimeInterval)initialDelay {
    if (![NSThread isMainThread]) {
        SpliceKit_executeOnMainThread(^{
            [self scheduleAutomaticRestoreAttemptsWithInitialDelay:initialDelay];
        });
        return;
    }

    dispatch_time_t start = dispatch_time(DISPATCH_TIME_NOW, (int64_t)(initialDelay * NSEC_PER_SEC));
    [self scheduleAutomaticRestoreAttempt:0 starting:start generation:++self.automaticRestoreGeneration];
}

@end
