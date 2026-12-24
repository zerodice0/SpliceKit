//
//  SpliceKitImmersivePreviewPanelRendering.mm
//  Schedules preview renders, maintains the decode cache and performance counters, and sends rendered frames to Vision Pro.
//

#import "SpliceKitImmersivePreviewPanelInternal.h"

@implementation SpliceKitImmersivePreviewPanel (Rendering)

- (uint64_t)bumpRenderGeneration {
    @synchronized (self) {
        self.renderGeneration += 1;
        return self.renderGeneration;
    }
}

- (BOOL)isRenderGenerationCurrent:(uint64_t)generation {
    @synchronized (self) {
        return generation == self.renderGeneration;
    }
}

- (void)invalidateDecodeCache {
    self.leftDecodedData = nil;
    self.rightDecodedData = nil;
    self.decodedWidth = 0;
    self.decodedHeight = 0;
    self.cachedFrameIndex = UINT32_MAX;
    self.cachedScaleHint = UINT32_MAX;
    self.cachedPath = @"";
    [self bumpRenderGeneration];
    @synchronized (self) {
        self.pendingRenderRequest = nil;
    }
    self.lastRenderedImage = nil;
    self.lastRenderedSnapshot = nil;
}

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

- (void)scheduleAsyncPreviewRenderInteractive:(BOOL)interactive {
    if (self.selectedPath.length == 0) return;

    uint32_t frameIndex = self.currentFrameIndex;
    uint32_t scaleHint = self.currentScaleHint;
    BOOL hasCachedDecode = ([self.cachedPath isEqualToString:self.selectedPath] &&
                            self.cachedFrameIndex == frameIndex &&
                            self.cachedScaleHint == scaleHint &&
                            self.leftDecodedData &&
                            self.rightDecodedData &&
                            self.decodedWidth > 0 &&
                            self.decodedHeight > 0);
    if (hasCachedDecode) {
        [self noteDecodeCacheHit];
    }

    NSData *leftDecodedData = hasCachedDecode ? self.leftDecodedData : nil;
    NSData *rightDecodedData = hasCachedDecode ? self.rightDecodedData : nil;
    size_t decodedWidth = hasCachedDecode ? self.decodedWidth : 0;
    size_t decodedHeight = hasCachedDecode ? self.decodedHeight : 0;
    NSString *eyeMode = [self.currentEyeMode copy];
    NSString *viewMode = [self.currentViewMode copy];
    NSInteger heroEyeIndex = self.currentHeroEyeIndex;
    double yaw = self.yawSlider.doubleValue;
    double pitch = self.pitchSlider.doubleValue;
    double fov = self.fovSlider.doubleValue;
    CGFloat backingScale = self.panel.backingScaleFactor > 0.0 ? self.panel.backingScaleFactor : NSScreen.mainScreen.backingScaleFactor;
    NSSize displaySize = self.imageView.bounds.size;
    NSDictionary *snapshot = [self statusSnapshot];
    uint64_t generation = [self bumpRenderGeneration];
    BOOL rendererReady = self.imageView.rendererReady;
    NSDictionary *request = @{
        @"leftDecodedData": leftDecodedData ?: NSData.data,
        @"rightDecodedData": rightDecodedData ?: NSData.data,
        @"decodedWidth": @(decodedWidth),
        @"decodedHeight": @(decodedHeight),
        @"eyeMode": eyeMode ?: @"hero",
        @"viewMode": viewMode ?: @"viewport",
        @"heroEyeIndex": @(heroEyeIndex),
        @"selectedPath": self.selectedPath ?: @"",
        @"frameIndex": @(frameIndex),
        @"scaleHint": @(scaleHint),
        @"clipSummary": self.clipSummary ?: @{},
        @"yaw": @(yaw),
        @"pitch": @(pitch),
        @"fov": @(fov),
        @"displayWidth": @(displaySize.width),
        @"displayHeight": @(displaySize.height),
        @"backingScale": @(backingScale),
        @"interactive": @(interactive),
        @"generation": @(generation),
        @"rendererReady": @(rendererReady),
        @"renderRequestToken": @(self.perfRenderRequestToken),
        @"renderRequestedAt": @(self.perfRenderRequestedAt),
        @"snapshot": snapshot ?: @{},
    };

    BOOL shouldStartWorker = NO;
    @synchronized (self) {
        self.pendingRenderRequest = request;
        if (!self.renderWorkerRunning) {
            self.renderWorkerRunning = YES;
            shouldStartWorker = YES;
        }
    }

    __weak SpliceKitImmersivePreviewPanel *weakSelf = self;
    if (shouldStartWorker) {
        dispatch_async(self.renderQueue, ^{
            [weakSelf drainScheduledPreviewRenders];
        });
    }

    if (interactive) {
        [self scheduleSettledFullQualityRenderFromGeneration:generation];
    }
}

- (void)drainScheduledPreviewRenders {
    @try {
        while (YES) {
            @autoreleasepool {
                NSDictionary *request = nil;
                @synchronized (self) {
                    request = self.pendingRenderRequest;
                    self.pendingRenderRequest = nil;
                    if (!request) {
                        self.renderWorkerRunning = NO;
                        return;
                    }
                }

                uint64_t generation = [request[@"generation"] respondsToSelector:@selector(unsignedLongLongValue)] ? [request[@"generation"] unsignedLongLongValue] : 0;
                BOOL interactive = [request[@"interactive"] respondsToSelector:@selector(boolValue)] && [request[@"interactive"] boolValue];
                BOOL rendererReady = [request[@"rendererReady"] respondsToSelector:@selector(boolValue)] && [request[@"rendererReady"] boolValue];

                @synchronized (self) {
                    NSDictionary *newerRequest = self.pendingRenderRequest;
                    if (newerRequest) {
                        uint64_t newerGeneration = [newerRequest[@"generation"] respondsToSelector:@selector(unsignedLongLongValue)] ? [newerRequest[@"generation"] unsignedLongLongValue] : 0;
                        if (newerGeneration > generation) {
                            continue;
                        }
                    }
                }

                NSData *leftDecodedData = [request[@"leftDecodedData"] isKindOfClass:[NSData class]] ? request[@"leftDecodedData"] : nil;
                NSData *rightDecodedData = [request[@"rightDecodedData"] isKindOfClass:[NSData class]] ? request[@"rightDecodedData"] : nil;
            size_t decodedWidth = [request[@"decodedWidth"] respondsToSelector:@selector(unsignedIntegerValue)] ? [request[@"decodedWidth"] unsignedIntegerValue] : 0;
            size_t decodedHeight = [request[@"decodedHeight"] respondsToSelector:@selector(unsignedIntegerValue)] ? [request[@"decodedHeight"] unsignedIntegerValue] : 0;
            NSString *eyeMode = [request[@"eyeMode"] isKindOfClass:[NSString class]] ? request[@"eyeMode"] : @"hero";
            NSString *viewMode = [request[@"viewMode"] isKindOfClass:[NSString class]] ? request[@"viewMode"] : @"viewport";
            NSInteger heroEyeIndex = [request[@"heroEyeIndex"] respondsToSelector:@selector(integerValue)] ? [request[@"heroEyeIndex"] integerValue] : 0;
            NSString *selectedPath = [request[@"selectedPath"] isKindOfClass:[NSString class]] ? request[@"selectedPath"] : @"";
            uint32_t frameIndex = [request[@"frameIndex"] respondsToSelector:@selector(unsignedIntValue)] ? [request[@"frameIndex"] unsignedIntValue] : 0;
            uint32_t scaleHint = [request[@"scaleHint"] respondsToSelector:@selector(unsignedIntValue)] ? [request[@"scaleHint"] unsignedIntValue] : 0;
            NSDictionary *clipSummary = [request[@"clipSummary"] isKindOfClass:[NSDictionary class]] ? request[@"clipSummary"] : @{};
            double yaw = [request[@"yaw"] respondsToSelector:@selector(doubleValue)] ? [request[@"yaw"] doubleValue] : 0.0;
            double pitch = [request[@"pitch"] respondsToSelector:@selector(doubleValue)] ? [request[@"pitch"] doubleValue] : 0.0;
            double fov = [request[@"fov"] respondsToSelector:@selector(doubleValue)] ? [request[@"fov"] doubleValue] : 110.0;
            NSSize displaySize = NSMakeSize([request[@"displayWidth"] respondsToSelector:@selector(doubleValue)] ? [request[@"displayWidth"] doubleValue] : 0.0,
                                            [request[@"displayHeight"] respondsToSelector:@selector(doubleValue)] ? [request[@"displayHeight"] doubleValue] : 0.0);
            CGFloat backingScale = [request[@"backingScale"] respondsToSelector:@selector(doubleValue)] ? [request[@"backingScale"] doubleValue] : 1.0;
            NSDictionary *snapshot = [request[@"snapshot"] isKindOfClass:[NSDictionary class]] ? request[@"snapshot"] : @{};
            uint64_t renderRequestToken = [request[@"renderRequestToken"] respondsToSelector:@selector(unsignedLongLongValue)] ? [request[@"renderRequestToken"] unsignedLongLongValue] : 0;
            CFTimeInterval renderRequestedAt = [request[@"renderRequestedAt"] respondsToSelector:@selector(doubleValue)] ? [request[@"renderRequestedAt"] doubleValue] : 0.0;
            BOOL decodedThisPass = NO;
            double decodeMs = 0.0;
            double leftEyeMs = 0.0;
            double rightEyeMs = 0.0;

            if (!leftDecodedData || !rightDecodedData || decodedWidth == 0 || decodedHeight == 0) {
                uint32_t leftWidth = 0, leftHeight = 0;
                uint32_t rightWidth = 0, rightHeight = 0;
                NSError *decodeError = nil;
                CFTimeInterval decodeStart = SKIPNow();
                CFTimeInterval leftStart = decodeStart;
                NSData *leftData = SKIPDecodeEyeBytes(selectedPath,
                                                      frameIndex,
                                                      scaleHint,
                                                      0,
                                                      clipSummary,
                                                      &leftWidth,
                                                      &leftHeight,
                                                      &decodeError);
                leftEyeMs = (SKIPNow() - leftStart) * 1000.0;
                if (!leftData) {
                    __weak SpliceKitImmersivePreviewPanel *weakSelf = self;
                    dispatch_async(dispatch_get_main_queue(), ^{
                        SpliceKitImmersivePreviewPanel *strongSelf = weakSelf;
                        if (!strongSelf || ![strongSelf isRenderGenerationCurrent:generation]) return;
                        [strongSelf setMessage:decodeError.localizedDescription ?: @"Unable to decode immersive left eye."];
                    });
                    continue;
                }

                CFTimeInterval rightStart = SKIPNow();
                NSData *rightData = SKIPDecodeEyeBytes(selectedPath,
                                                       frameIndex,
                                                       scaleHint,
                                                       1,
                                                       clipSummary,
                                                       &rightWidth,
                                                       &rightHeight,
                                                       &decodeError);
                rightEyeMs = (SKIPNow() - rightStart) * 1000.0;
                if (!rightData) {
                    __weak SpliceKitImmersivePreviewPanel *weakSelf = self;
                    dispatch_async(dispatch_get_main_queue(), ^{
                        SpliceKitImmersivePreviewPanel *strongSelf = weakSelf;
                        if (!strongSelf || ![strongSelf isRenderGenerationCurrent:generation]) return;
                        [strongSelf setMessage:decodeError.localizedDescription ?: @"Unable to decode immersive right eye."];
                    });
                    continue;
                }

                if (leftWidth != rightWidth || leftHeight != rightHeight) {
                    __weak SpliceKitImmersivePreviewPanel *weakSelf = self;
                    dispatch_async(dispatch_get_main_queue(), ^{
                        SpliceKitImmersivePreviewPanel *strongSelf = weakSelf;
                        if (!strongSelf || ![strongSelf isRenderGenerationCurrent:generation]) return;
                        [strongSelf setMessage:@"Decoded immersive eye sizes do not match."];
                    });
                    continue;
                }

                leftDecodedData = leftData;
                rightDecodedData = rightData;
                decodedWidth = leftWidth;
                decodedHeight = leftHeight;
                decodeMs = (SKIPNow() - decodeStart) * 1000.0;
                decodedThisPass = YES;

                @synchronized (self) {
                    NSDictionary *newerRequest = self.pendingRenderRequest;
                    if (newerRequest) {
                        uint64_t newerGeneration = [newerRequest[@"generation"] respondsToSelector:@selector(unsignedLongLongValue)] ? [newerRequest[@"generation"] unsignedLongLongValue] : 0;
                        if (newerGeneration > generation) {
                            continue;
                        }
                    }
                }
            }

            if (rendererReady) {
                __weak SpliceKitImmersivePreviewPanel *weakSelf = self;
                dispatch_async(dispatch_get_main_queue(), ^{
                    SpliceKitImmersivePreviewPanel *strongSelf = weakSelf;
                    if (!strongSelf || ![strongSelf isRenderGenerationCurrent:generation]) return;
                    strongSelf.leftDecodedData = leftDecodedData;
                    strongSelf.rightDecodedData = rightDecodedData;
                    strongSelf.decodedWidth = decodedWidth;
                    strongSelf.decodedHeight = decodedHeight;
                    strongSelf.cachedPath = selectedPath ?: @"";
                    strongSelf.cachedFrameIndex = frameIndex;
                    strongSelf.cachedScaleHint = scaleHint;
                    if (decodedThisPass) {
                        [strongSelf noteDecodeDurationMs:decodeMs leftEyeMs:leftEyeMs rightEyeMs:rightEyeMs];
                    }
                    strongSelf.lastRenderedSnapshot = [strongSelf statusSnapshot];
                    [strongSelf.imageView syncFromBackend];
                    [[SKIPImmersiveViewerOverlayHost sharedHost] syncImageFromBackend];
                    [strongSelf refreshUIState];
                    [strongSelf logPerformanceIfNeeded];
                });
                continue;
            }

            CFTimeInterval renderStart = SKIPNow();
            NSDictionary *imageData = SKIPBuildPreviewImageData(leftDecodedData,
                                                                rightDecodedData,
                                                                decodedWidth,
                                                                decodedHeight,
                                                                eyeMode,
                                                                viewMode,
                                                                heroEyeIndex,
                                                                yaw,
                                                                pitch,
                                                                fov,
                                                                displaySize,
                                                                backingScale,
                                                                interactive);
            NSData *packed = [imageData[@"data"] isKindOfClass:[NSData class]] ? imageData[@"data"] : nil;
            size_t width = [imageData[@"width"] respondsToSelector:@selector(unsignedIntegerValue)] ? [imageData[@"width"] unsignedIntegerValue] : 0;
            size_t height = [imageData[@"height"] respondsToSelector:@selector(unsignedIntegerValue)] ? [imageData[@"height"] unsignedIntegerValue] : 0;
            double renderMs = (SKIPNow() - renderStart) * 1000.0;
            if (!packed || width == 0 || height == 0) {
                continue;
            }

            @synchronized (self) {
                NSDictionary *newerRequest = self.pendingRenderRequest;
                if (newerRequest) {
                    uint64_t newerGeneration = [newerRequest[@"generation"] respondsToSelector:@selector(unsignedLongLongValue)] ? [newerRequest[@"generation"] unsignedLongLongValue] : 0;
                    if (newerGeneration > generation) {
                        continue;
                    }
                }
            }

                __weak SpliceKitImmersivePreviewPanel *weakSelf = self;
                dispatch_async(dispatch_get_main_queue(), ^{
                    SpliceKitImmersivePreviewPanel *strongSelf = weakSelf;
                if (!strongSelf || ![strongSelf isRenderGenerationCurrent:generation]) return;
                NSImage *image = SKIPImageFromBGRAData(packed, width, height);
                if (!image) return;
                double requestLatencyMs = renderRequestedAt > 0.0 ? ((SKIPNow() - renderRequestedAt) * 1000.0) : 0.0;
                (void)renderRequestToken;
                strongSelf.leftDecodedData = leftDecodedData;
                strongSelf.rightDecodedData = rightDecodedData;
                strongSelf.decodedWidth = decodedWidth;
                strongSelf.decodedHeight = decodedHeight;
                strongSelf.cachedPath = selectedPath ?: @"";
                strongSelf.cachedFrameIndex = frameIndex;
                strongSelf.cachedScaleHint = scaleHint;
                if (decodedThisPass) {
                    [strongSelf noteDecodeDurationMs:decodeMs leftEyeMs:leftEyeMs rightEyeMs:rightEyeMs];
                }
                [strongSelf noteCPURenderDurationMs:renderMs requestLatencyMs:requestLatencyMs];
                strongSelf.lastRenderedImage = image;
                strongSelf.lastRenderedSnapshot = [strongSelf statusSnapshot];
                strongSelf.imageView.image = image;
                [[SKIPImmersiveViewerOverlayHost sharedHost] syncImageFromBackend];
                [strongSelf refreshUIState];
                [strongSelf logPerformanceIfNeeded];
            });
            }
        }
    } @catch (NSException *exception) {
        NSString *message = [NSString stringWithFormat:@"Immersive preview render failed: %@",
                             exception.reason ?: exception.name ?: @"unknown exception"];
        SpliceKit_log(@"[ImmersivePreview] render worker exception: %@ %@", exception.name, exception.reason);
        @synchronized (self) {
            self.renderWorkerRunning = NO;
        }
        __weak SpliceKitImmersivePreviewPanel *weakSelf = self;
        dispatch_async(dispatch_get_main_queue(), ^{
            SpliceKitImmersivePreviewPanel *strongSelf = weakSelf;
            [strongSelf setMessage:message];
        });
    }
}

- (void)scheduleSettledFullQualityRenderFromGeneration:(uint64_t)generation {
    __weak SpliceKitImmersivePreviewPanel *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.12 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        SpliceKitImmersivePreviewPanel *strongSelf = weakSelf;
        if (!strongSelf || ![strongSelf isRenderGenerationCurrent:generation]) return;
        [strongSelf scheduleAsyncPreviewRenderInteractive:NO];
    });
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
