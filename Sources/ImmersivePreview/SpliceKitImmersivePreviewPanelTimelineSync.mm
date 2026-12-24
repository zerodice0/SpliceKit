//
//  SpliceKitImmersivePreviewPanelTimelineSync.mm
//  Synchronizes the immersive preview frame with the timeline playhead.
//

#import "SpliceKitImmersivePreviewPanelInternal.h"

@implementation SpliceKitImmersivePreviewPanel (TimelineSync)

- (NSString *)resolvedPathForTimelineItem:(id)item rawPath:(NSString *)path {
    if (!path.length || [path isEqualToString:self.selectedPath]) return path;
    if (item == self.timelinePathItem && [path isEqualToString:self.timelinePathSource]) {
        return self.resolvedTimelinePath;
    }

    self.timelinePathItem = item;
    self.timelinePathSource = path;
    self.resolvedTimelinePath = nil;
    __weak id requestedItem = item;
    dispatch_async(self.metadataQueue, ^{
        NSString *resolved = path;
        @try {
            resolved = SKIPNormalizeImmersiveMediaPath(path);
        } @catch (NSException *exception) {
            SpliceKit_log(@"[ImmersivePreview] Could not resolve timeline media path: %@", exception.reason ?: exception.name);
        }
        SpliceKit_executeOnMainThreadAsync(^{
            id item = requestedItem;
            if (item && item == self.timelinePathItem && [path isEqualToString:self.timelinePathSource]) {
                self.resolvedTimelinePath = resolved;
                self.lastTimelineSyncSnapshot = nil;
            }
        });
    });
    return nil;
}

- (NSDictionary *)timelineSyncSnapshot {
    NSMutableDictionary *snapshot = [@{
        @"available": @NO,
        @"active": @NO,
        @"matchesLoadedClip": @NO,
        @"timelinePath": @"",
        @"playheadSeconds": @0.0,
        @"clipStartSeconds": @0.0,
        @"clipEndSeconds": @0.0,
        @"sourceSeconds": @0.0,
        @"frameIndex": @([self currentFrameIndex]),
    } mutableCopy];

    if (self.selectedPath.length == 0) {
        return [snapshot copy];
    }

    SKIP_CMTime playhead = {0};
    id context = nil;
    if (!SKIPCurrentTimelineTimeAndContext(&playhead, &context, NULL)) {
        return [snapshot copy];
    }

    snapshot[@"available"] = @YES;
    snapshot[@"playheadSeconds"] = @(SKIPSecondsFromCMTime(playhead));

    id item = SKIPTimelineClipNearPlayhead();
    if (!item) {
        return [snapshot copy];
    }

    NSURL *mediaURL = SKIPDirectMediaURLForClipObject(item);
    NSString *timelinePath = mediaURL.path ?: @"";
    NSString *resolvedTimelinePath = [self resolvedPathForTimelineItem:item rawPath:timelinePath];
    snapshot[@"timelinePath"] = resolvedTimelinePath.length > 0 ? resolvedTimelinePath : timelinePath;

    BOOL matchesLoadedClip = (resolvedTimelinePath.length > 0 && [resolvedTimelinePath isEqualToString:self.selectedPath]);
    snapshot[@"matchesLoadedClip"] = @(matchesLoadedClip);

    double playheadSeconds = 0.0;
    double clipStartSeconds = 0.0;
    double clipEndSeconds = 0.0;
    double sourceSeconds = 0.0;
    double frameRate = [self.clipSummary[@"frameRate"] respondsToSelector:@selector(doubleValue)]
        ? [self.clipSummary[@"frameRate"] doubleValue]
        : 0.0;
    NSInteger frameCount = [self.clipSummary[@"frameCount"] respondsToSelector:@selector(integerValue)]
        ? [self.clipSummary[@"frameCount"] integerValue]
        : (NSInteger)MAX(0.0, self.frameSlider.maxValue + 1.0);
    double maxSourceSeconds = (frameRate > 0.0 && frameCount > 0)
        ? ((double)frameCount / frameRate)
        : 0.0;
    if (!SKIPClipSourceSecondsAtPlayhead(item,
                                         context,
                                         playhead,
                                         maxSourceSeconds,
                                         &playheadSeconds,
                                         &clipStartSeconds,
                                         &clipEndSeconds,
                                         &sourceSeconds)) {
        return [snapshot copy];
    }

    snapshot[@"playheadSeconds"] = @(playheadSeconds);
    snapshot[@"clipStartSeconds"] = @(clipStartSeconds);
    snapshot[@"clipEndSeconds"] = @(clipEndSeconds);
    snapshot[@"sourceSeconds"] = @(sourceSeconds);

    if (frameRate <= 0.0 || frameCount <= 0) {
        return [snapshot copy];
    }

    NSInteger frameIndex = (NSInteger)llround(MAX(0.0, sourceSeconds) * frameRate);
    frameIndex = MIN(MAX(frameIndex, 0), frameCount - 1);
    snapshot[@"frameIndex"] = @(frameIndex);
    snapshot[@"active"] = @(matchesLoadedClip);
    return [snapshot copy];
}

- (BOOL)syncFrameIndexToTimelinePlayheadAndReturnChange:(BOOL *)outChanged error:(NSError **)error {
    if (outChanged) *outChanged = NO;
    self.lastTimelineSyncSnapshot = [self timelineSyncSnapshot];

    BOOL active = [self.lastTimelineSyncSnapshot[@"active"] boolValue];
    if (!active) return NO;

    NSInteger syncedFrameIndex = [self.lastTimelineSyncSnapshot[@"frameIndex"] integerValue];
    NSInteger currentFrameIndex = [self currentFrameIndex];
    if (syncedFrameIndex == currentFrameIndex) return YES;

    [self setFrameIndexValue:syncedFrameIndex];
    if (outChanged) *outChanged = YES;
    if (error) *error = nil;
    return YES;
}

- (void)timelineSyncTimerFired:(NSTimer *)timer {
    if (self.selectedPath.length == 0) return;

    @try {
        BOOL changed = NO;
        [self syncFrameIndexToTimelinePlayheadAndReturnChange:&changed error:nil];
        if (!changed) return;

        NSError *error = nil;
        BOOL ok = [self requestPreviewRenderInteractive:NO error:&error];
        [self setMessage:ok ? @"" : error.localizedDescription];
    } @catch (NSException *exception) {
        [timer invalidate];
        self.timelineSyncTimer = nil;
        SpliceKit_log(@"[ImmersivePreview] Timeline sync failed: %@", exception.reason ?: exception.name);
    }
}

- (void)updateTimelineSyncTimer {
    BOOL shouldRun = self.selectedPath.length > 0 && (self.isVisible || self.isViewerVisible);
    if (shouldRun) {
        if (!self.timelineSyncTimer) {
            self.timelineSyncTimer = [NSTimer scheduledTimerWithTimeInterval:(1.0 / 15.0)
                                                                     target:self
                                                                   selector:@selector(timelineSyncTimerFired:)
                                                                   userInfo:nil
                                                                    repeats:YES];
            self.timelineSyncTimer.tolerance = 0.02;
        }
    } else if (self.timelineSyncTimer) {
        [self.timelineSyncTimer invalidate];
        self.timelineSyncTimer = nil;
    }
}

@end
