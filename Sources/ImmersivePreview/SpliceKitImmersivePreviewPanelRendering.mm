//
//  SpliceKitImmersivePreviewPanelRendering.mm
//  Handles preview render requests, interactions, and performance and status snapshots.
//

#import "SpliceKitImmersivePreviewPanelInternal.h"

@implementation SpliceKitImmersivePreviewPanel (Rendering)

- (void)resetPerformanceCounters {
    self.previewRequestCount = 0;
    self.interactivePreviewRequestCount = 0;
    self.lastPreviewRequestTimestamp = 0.0;
    self.lastPreviewRequestIntervalMs = 0.0;
    self.totalPreviewRequestIntervalMs = 0.0;
    self.maxPreviewRequestIntervalMs = 0.0;
    self.previewRequestIntervalSamples = 0;
    self.rollingRequestFPS = 0.0;
    self.rollingRequestWindowStart = 0.0;
    self.rollingRequestWindowCount = 0;
    self.decodeCount = 0;
    self.decodeCacheHitCount = 0;
    self.lastDecodeMs = 0.0;
    self.totalDecodeMs = 0.0;
    self.maxDecodeMs = 0.0;
    self.lastLeftEyeDecodeMs = 0.0;
    self.lastRightEyeDecodeMs = 0.0;
    self.totalLeftEyeDecodeMs = 0.0;
    self.totalRightEyeDecodeMs = 0.0;
    self.cpuRenderCount = 0;
    self.lastCpuRenderMs = 0.0;
    self.totalCpuRenderMs = 0.0;
    self.maxCpuRenderMs = 0.0;
    self.lastCpuRenderTimestamp = 0.0;
    self.lastCpuRenderIntervalMs = 0.0;
    self.totalCpuRenderIntervalMs = 0.0;
    self.maxCpuRenderIntervalMs = 0.0;
    self.cpuRenderIntervalSamples = 0;
    self.rollingCpuRenderFPS = 0.0;
    self.rollingCpuRenderWindowStart = 0.0;
    self.rollingCpuRenderWindowCount = 0;
    self.lastCpuRequestLatencyMs = 0.0;
    self.totalCpuRequestLatencyMs = 0.0;
    self.maxCpuRequestLatencyMs = 0.0;
    self.cpuRequestLatencySamples = 0;
    self.perfRenderRequestToken = 0;
    self.perfRenderRequestedAt = 0.0;
    self.lastPerfLogTimestamp = 0.0;
    [self.imageView resetRendererPerformanceCounters];
}

- (void)notePreviewRequestInteractive:(BOOL)interactive {
    CFTimeInterval now = SKIPNow();
    self.previewRequestCount += 1;
    if (interactive) self.interactivePreviewRequestCount += 1;

    if (self.lastPreviewRequestTimestamp > 0.0) {
        double intervalMs = (now - self.lastPreviewRequestTimestamp) * 1000.0;
        self.lastPreviewRequestIntervalMs = intervalMs;
        self.totalPreviewRequestIntervalMs += intervalMs;
        self.maxPreviewRequestIntervalMs = MAX(self.maxPreviewRequestIntervalMs, intervalMs);
        self.previewRequestIntervalSamples += 1;
    }
    self.lastPreviewRequestTimestamp = now;

    if (self.rollingRequestWindowStart <= 0.0 || (now - self.rollingRequestWindowStart) >= 1.0) {
        double windowDuration = MAX(now - self.rollingRequestWindowStart, 0.001);
        self.rollingRequestFPS = self.rollingRequestWindowStart > 0.0
            ? ((double)self.rollingRequestWindowCount / windowDuration)
            : 1.0;
        self.rollingRequestWindowStart = now;
        self.rollingRequestWindowCount = 1;
    } else {
        self.rollingRequestWindowCount += 1;
        self.rollingRequestFPS = (double)self.rollingRequestWindowCount / MAX(now - self.rollingRequestWindowStart, 0.001);
    }

    self.perfRenderRequestToken += 1;
    self.perfRenderRequestedAt = now;
}

- (void)noteDecodeCacheHit {
    self.decodeCacheHitCount += 1;
}

- (void)noteDecodeDurationMs:(double)decodeMs leftEyeMs:(double)leftEyeMs rightEyeMs:(double)rightEyeMs {
    self.decodeCount += 1;
    self.lastDecodeMs = decodeMs;
    self.totalDecodeMs += decodeMs;
    self.maxDecodeMs = MAX(self.maxDecodeMs, decodeMs);
    self.lastLeftEyeDecodeMs = leftEyeMs;
    self.lastRightEyeDecodeMs = rightEyeMs;
    self.totalLeftEyeDecodeMs += leftEyeMs;
    self.totalRightEyeDecodeMs += rightEyeMs;
}

- (void)noteCPURenderDurationMs:(double)renderMs requestLatencyMs:(double)requestLatencyMs {
    CFTimeInterval now = SKIPNow();
    self.cpuRenderCount += 1;
    self.lastCpuRenderMs = renderMs;
    self.totalCpuRenderMs += renderMs;
    self.maxCpuRenderMs = MAX(self.maxCpuRenderMs, renderMs);

    if (self.lastCpuRenderTimestamp > 0.0) {
        double intervalMs = (now - self.lastCpuRenderTimestamp) * 1000.0;
        self.lastCpuRenderIntervalMs = intervalMs;
        self.totalCpuRenderIntervalMs += intervalMs;
        self.maxCpuRenderIntervalMs = MAX(self.maxCpuRenderIntervalMs, intervalMs);
        self.cpuRenderIntervalSamples += 1;
    }
    self.lastCpuRenderTimestamp = now;

    if (self.rollingCpuRenderWindowStart <= 0.0 || (now - self.rollingCpuRenderWindowStart) >= 1.0) {
        double windowDuration = MAX(now - self.rollingCpuRenderWindowStart, 0.001);
        self.rollingCpuRenderFPS = self.rollingCpuRenderWindowStart > 0.0
            ? ((double)self.rollingCpuRenderWindowCount / windowDuration)
            : 1.0;
        self.rollingCpuRenderWindowStart = now;
        self.rollingCpuRenderWindowCount = 1;
    } else {
        self.rollingCpuRenderWindowCount += 1;
        self.rollingCpuRenderFPS = (double)self.rollingCpuRenderWindowCount / MAX(now - self.rollingCpuRenderWindowStart, 0.001);
    }

    if (requestLatencyMs > 0.0) {
        self.lastCpuRequestLatencyMs = requestLatencyMs;
        self.totalCpuRequestLatencyMs += requestLatencyMs;
        self.maxCpuRequestLatencyMs = MAX(self.maxCpuRequestLatencyMs, requestLatencyMs);
        self.cpuRequestLatencySamples += 1;
    }
}

- (NSDictionary *)metalRenderStateSnapshot {
    return @{
        @"path": self.selectedPath ?: @"",
        @"leftData": self.leftDecodedData ?: NSData.data,
        @"rightData": self.rightDecodedData ?: NSData.data,
        @"decodedWidth": @(self.decodedWidth),
        @"decodedHeight": @(self.decodedHeight),
        @"eyeMode": self.currentEyeMode ?: @"hero",
        @"viewMode": self.currentViewMode ?: @"viewport",
        @"heroEyeIndex": @(self.currentHeroEyeIndex),
        @"yaw": @(self.yawSlider.doubleValue),
        @"pitch": @(self.pitchSlider.doubleValue),
        @"fov": @(self.fovSlider.doubleValue),
        @"frameIndex": @([self currentFrameIndex]),
        @"renderRequestToken": @(self.perfRenderRequestToken),
        @"renderRequestedAt": @(self.perfRenderRequestedAt),
    };
}

- (BOOL)requestPreviewRenderInteractive:(BOOL)interactive error:(NSError **)error {
    [self syncFrameIndexToTimelinePlayheadAndReturnChange:NULL error:nil];
    [self notePreviewRequestInteractive:interactive];
    if (self.selectedPath.length == 0) {
        if (error) {
            *error = [NSError errorWithDomain:@"SpliceKitImmersivePreview" code:-22
                                     userInfo:@{NSLocalizedDescriptionKey: @"No immersive BRAW clip loaded"}];
        }
        return NO;
    }
    [self scheduleAsyncPreviewRenderInteractive:interactive];
    return YES;
}

- (BOOL)refreshPreviewWithError:(NSError **)error {
    [self syncFrameIndexToTimelinePlayheadAndReturnChange:NULL error:nil];
    [self notePreviewRequestInteractive:NO];
    if (self.selectedPath.length == 0) {
        if (error) {
            *error = [NSError errorWithDomain:@"SpliceKitImmersivePreview" code:-22
                                     userInfo:@{NSLocalizedDescriptionKey: @"No immersive BRAW clip loaded"}];
        }
        return NO;
    }
    [self scheduleAsyncPreviewRenderInteractive:NO];
    return YES;
}

- (void)previewDraggedByDelta:(NSPoint)delta ended:(BOOL)ended {
    if (![self.currentViewMode isEqualToString:@"viewport"]) return;

    if (ended) {
        [self scheduleAsyncPreviewRenderInteractive:NO];
        return;
    }

    CGFloat width = MAX(1.0, NSWidth(self.imageView.bounds));
    CGFloat height = MAX(1.0, NSHeight(self.imageView.bounds));
    double yawScale = MAX(60.0, self.fovSlider.doubleValue);
    double pitchScale = MAX(45.0, self.fovSlider.doubleValue * 0.75);

    self.suppressViewportRefresh = YES;
    self.yawSlider.doubleValue = SKIPClamp(self.yawSlider.doubleValue - ((delta.x / width) * yawScale),
                                           self.yawSlider.minValue,
                                           self.yawSlider.maxValue);
    self.pitchSlider.doubleValue = SKIPClamp(self.pitchSlider.doubleValue + ((delta.y / height) * pitchScale),
                                             self.pitchSlider.minValue,
                                             self.pitchSlider.maxValue);
    self.suppressViewportRefresh = NO;

    [self setMessage:@""];
    [self scheduleAsyncPreviewRenderInteractive:YES];
}

- (void)previewScrolledByDeltaY:(CGFloat)deltaY {
    if (![self.currentViewMode isEqualToString:@"viewport"]) return;

    self.suppressViewportRefresh = YES;
    self.fovSlider.doubleValue = SKIPClamp(self.fovSlider.doubleValue - (deltaY * 0.2),
                                           self.fovSlider.minValue,
                                           self.fovSlider.maxValue);
    self.suppressViewportRefresh = NO;

    [self setMessage:@""];
    [self scheduleAsyncPreviewRenderInteractive:YES];
}

- (BOOL)sendCurrentFrameToVisionPro:(NSError **)error {
    if (self.selectedPath.length == 0) {
        if (error) {
            *error = [NSError errorWithDomain:@"SpliceKitImmersivePreview" code:-25
                                     userInfo:@{NSLocalizedDescriptionKey: @"No immersive BRAW clip loaded"}];
        }
        return NO;
    }
    return [[SpliceKitVisionPro shared] pushBRAWFrameAtPath:self.selectedPath
                                                 frameIndex:self.currentFrameIndex
                                                  scaleHint:self.currentScaleHint
                                                      error:error];
}

- (NSDictionary *)performanceSnapshot {
    NSDictionary *panelRendererPerf = [self.imageView rendererPerformanceSnapshot] ?: @{};
    SKIPImmersiveViewerOverlayHost *overlayHost = [SKIPImmersiveViewerOverlayHost sharedHost];
    NSDictionary *overlayRendererPerf = [overlayHost rendererPerformanceSnapshot] ?: @{};
    BOOL viewerVisible = overlayHost.isVisible;
    double avgCpuRenderMs = self.cpuRenderCount > 0 ? (self.totalCpuRenderMs / (double)self.cpuRenderCount) : 0.0;
    double avgCpuRenderIntervalMs = self.cpuRenderIntervalSamples > 0 ? (self.totalCpuRenderIntervalMs / (double)self.cpuRenderIntervalSamples) : 0.0;
    double avgCpuRequestLatencyMs = self.cpuRequestLatencySamples > 0 ? (self.totalCpuRequestLatencyMs / (double)self.cpuRequestLatencySamples) : 0.0;
    NSDictionary *cpuRendererPerf = @{
        @"renderer": @"cpu_fallback",
        @"renderCount": @(self.cpuRenderCount),
        @"lastRenderMs": @(self.lastCpuRenderMs),
        @"avgRenderMs": @(avgCpuRenderMs),
        @"maxRenderMs": @(self.maxCpuRenderMs),
        @"lastRenderIntervalMs": @(self.lastCpuRenderIntervalMs),
        @"avgRenderIntervalMs": @(avgCpuRenderIntervalMs),
        @"maxRenderIntervalMs": @(self.maxCpuRenderIntervalMs),
        @"recentRenderFPS": @(self.rollingCpuRenderFPS),
        @"lastRequestLatencyMs": @(self.lastCpuRequestLatencyMs),
        @"avgRequestLatencyMs": @(avgCpuRequestLatencyMs),
        @"maxRequestLatencyMs": @(self.maxCpuRequestLatencyMs),
    };
    NSDictionary *surfaceRendererPerf = viewerVisible ? overlayRendererPerf : panelRendererPerf;
    BOOL surfaceUsesMetal = [[surfaceRendererPerf[@"renderer"] lowercaseString] isEqualToString:@"metal"];
    NSDictionary *rendererPerf = surfaceUsesMetal ? surfaceRendererPerf : cpuRendererPerf;
    double avgDecodeMs = self.decodeCount > 0 ? (self.totalDecodeMs / (double)self.decodeCount) : 0.0;
    double avgLeftEyeDecodeMs = self.decodeCount > 0 ? (self.totalLeftEyeDecodeMs / (double)self.decodeCount) : 0.0;
    double avgRightEyeDecodeMs = self.decodeCount > 0 ? (self.totalRightEyeDecodeMs / (double)self.decodeCount) : 0.0;
    double avgRequestIntervalMs = self.previewRequestIntervalSamples > 0
        ? (self.totalPreviewRequestIntervalMs / (double)self.previewRequestIntervalSamples)
        : 0.0;
    double decodeRequestCount = (double)(self.decodeCount + self.decodeCacheHitCount);
    double decodeCacheHitRate = decodeRequestCount > 0.0
        ? ((double)self.decodeCacheHitCount / decodeRequestCount)
        : 0.0;

    return @{
        @"overlayVisible": @(viewerVisible),
        @"renderer": rendererPerf[@"renderer"] ?: (self.imageView.rendererReady ? @"metal" : @"cpu_fallback"),
        @"previewRequests": @(self.previewRequestCount),
        @"interactivePreviewRequests": @(self.interactivePreviewRequestCount),
        @"recentPreviewRequestFPS": @(self.rollingRequestFPS),
        @"lastPreviewRequestIntervalMs": @(self.lastPreviewRequestIntervalMs),
        @"avgPreviewRequestIntervalMs": @(avgRequestIntervalMs),
        @"maxPreviewRequestIntervalMs": @(self.maxPreviewRequestIntervalMs),
        @"decodeCount": @(self.decodeCount),
        @"decodeCacheHitCount": @(self.decodeCacheHitCount),
        @"decodeCacheHitRate": @(decodeCacheHitRate),
        @"lastDecodeMs": @(self.lastDecodeMs),
        @"avgDecodeMs": @(avgDecodeMs),
        @"maxDecodeMs": @(self.maxDecodeMs),
        @"lastLeftEyeDecodeMs": @(self.lastLeftEyeDecodeMs),
        @"lastRightEyeDecodeMs": @(self.lastRightEyeDecodeMs),
        @"avgLeftEyeDecodeMs": @(avgLeftEyeDecodeMs),
        @"avgRightEyeDecodeMs": @(avgRightEyeDecodeMs),
        @"cpuRendererPerf": cpuRendererPerf,
        @"panelRendererPerf": panelRendererPerf,
        @"overlayRendererPerf": overlayRendererPerf,
        @"rendererPerf": rendererPerf,
    };
}

- (void)logPerformanceIfNeeded {
    self.lastPerfLogTimestamp = SKIPNow();
}

- (NSDictionary *)statusSnapshot {
    BOOL nativeViewerVisible = SKIPNativeFCP360ViewerIsVisible();
    if (!nativeViewerVisible && self.nativeViewerRestoreState) {
        SKIPSetNativeFCP360ProjectionPatchEnabled(NO);
        NSDictionary *restoreStatus = SKIPRestoreNativeFCP360State(self.nativeViewerRestoreState, @"nativeViewerClosed");
        NSMutableDictionary *updatedStatus = [self.lastNativeViewerStatus mutableCopy] ?: [NSMutableDictionary dictionary];
        updatedStatus[@"restore"] = restoreStatus ?: @{};
        updatedStatus[@"visible"] = @NO;
        self.lastNativeViewerStatus = [updatedStatus copy];
        self.nativeViewerRestoreState = nil;
    }
    return @{
        @"visible": @(self.isVisible),
        @"viewerVisible": @(self.isViewerVisible),
        @"nativeViewerVisible": @(nativeViewerVisible),
        @"nativeRestoreStateActive": @(self.nativeViewerRestoreState != nil),
        @"nativeProjectionPatch": SKIPNativeFCP360ProjectionPatchStats(),
        @"path": self.selectedPath ?: @"",
        @"frameIndex": @([self currentFrameIndex]),
        @"frameCount": @((NSInteger)MAX(0, self.frameSlider.maxValue) + 1),
        @"eyeMode": self.currentEyeMode ?: @"",
        @"viewMode": self.currentViewMode ?: @"",
        @"scaleHint": @(self.currentScaleHint),
        @"yaw": @(self.yawSlider.doubleValue),
        @"pitch": @(self.pitchSlider.doubleValue),
        @"fov": @(self.fovSlider.doubleValue),
        @"decodedWidth": @(self.decodedWidth),
        @"decodedHeight": @(self.decodedHeight),
        @"clipSummary": self.clipSummary ?: @{},
        @"nativeViewer": self.lastNativeViewerStatus ?: @{},
        @"timelineSync": self.lastTimelineSyncSnapshot ?: [self timelineSyncSnapshot],
        @"perf": [self performanceSnapshot],
    };
}

@end
