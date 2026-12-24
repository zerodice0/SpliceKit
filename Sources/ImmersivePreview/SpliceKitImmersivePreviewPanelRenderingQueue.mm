//
//  SpliceKitImmersivePreviewPanelRenderingQueue.mm
//  Schedules preview rendering, manages generations and decoded frames, and drains the render queue.
//

#import "SpliceKitImmersivePreviewPanelInternal.h"

@implementation SpliceKitImmersivePreviewPanel (RenderQueue)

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

@end
