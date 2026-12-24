//
//  SpliceKitImmersivePreviewPanelImageView.mm
//  Displays immersive preview frames and handles gestures, texture uploads, and draw callbacks.
//

#import "SpliceKitImmersivePreviewPanelInternal.h"

typedef NS_ENUM(uint32_t, SKIPImmersivePreviewEyeMode) {
    SKIPImmersivePreviewEyeModeHero = 0,
    SKIPImmersivePreviewEyeModeLeft = 1,
    SKIPImmersivePreviewEyeModeRight = 2,
    SKIPImmersivePreviewEyeModeStereo = 3,
};

typedef NS_ENUM(uint32_t, SKIPImmersivePreviewViewMode) {
    SKIPImmersivePreviewViewModeLens = 0,
    SKIPImmersivePreviewViewModeViewport = 1,
    SKIPImmersivePreviewViewModeLatLong = 2,
};

typedef struct {
    uint32_t drawableWidth;
    uint32_t drawableHeight;
    uint32_t sourceWidth;
    uint32_t sourceHeight;
    uint32_t eyeMode;
    uint32_t viewMode;
    uint32_t heroEyeIndex;
    uint32_t reserved;
    float yawRadians;
    float pitchRadians;
    float fovRadians;
    float gapFraction;
} SKIPImmersivePreviewMetalUniforms;

@interface SKIPInteractiveImageView ()
@property (nonatomic, weak) SpliceKitImmersivePreviewPanel *backend;
@property (nonatomic, strong) id<MTLCommandQueue> renderCommandQueue;
@property (nonatomic, strong) id<MTLSamplerState> samplerState;
@property (nonatomic, strong) id<MTLRenderPipelineState> pipelineState;
@property (nonatomic, strong) id<MTLTexture> leftTexture;
@property (nonatomic, strong) id<MTLTexture> rightTexture;
@property (nonatomic, strong) id<MTLCommandBuffer> inFlightCommandBuffer;
@property (nonatomic, strong) NSData *uploadedLeftData;
@property (nonatomic, strong) NSData *uploadedRightData;
@property (nonatomic, strong) NSImageView *cpuFallbackView;
@property (nonatomic) size_t uploadedWidth;
@property (nonatomic) size_t uploadedHeight;
@property (nonatomic) SKIPImmersivePreviewMetalUniforms uniforms;
@property (nonatomic) BOOL rendererReady;
@property (nonatomic) uint64_t syncRequestCount;
@property (nonatomic) uint64_t textureUploadCount;
@property (nonatomic) NSUInteger uploadedByteCount;
@property (nonatomic) double lastTextureUploadMs;
@property (nonatomic) double totalTextureUploadMs;
@property (nonatomic) double maxTextureUploadMs;
@property (nonatomic) uint64_t drawCount;
@property (nonatomic) double lastDrawDurationMs;
@property (nonatomic) double totalDrawDurationMs;
@property (nonatomic) double maxDrawDurationMs;
@property (nonatomic) CFTimeInterval lastDrawTimestamp;
@property (nonatomic) double lastDrawIntervalMs;
@property (nonatomic) double totalDrawIntervalMs;
@property (nonatomic) double maxDrawIntervalMs;
@property (nonatomic) uint64_t drawIntervalSamples;
@property (nonatomic) double rollingDrawFPS;
@property (nonatomic) CFTimeInterval rollingWindowStart;
@property (nonatomic) uint64_t rollingWindowDrawCount;
@property (nonatomic) uint64_t pendingRenderToken;
@property (nonatomic) CFTimeInterval pendingRenderRequestedAt;
@property (nonatomic) uint64_t lastPresentedRenderToken;
@property (nonatomic) double lastRequestLatencyMs;
@property (nonatomic) double totalRequestLatencyMs;
@property (nonatomic) double maxRequestLatencyMs;
@property (nonatomic) uint64_t requestLatencySamples;
@end

@implementation SKIPInteractiveImageView

- (instancetype)initWithFrame:(NSRect)frameRect {
    id<MTLDevice> device = SKIPImmersivePreviewMetalDevice();
    self = [super initWithFrame:frameRect device:device];
    if (!self) return nil;

    self.backend = [SpliceKitImmersivePreviewPanel sharedPanel];
    self.enableSetNeedsDisplay = YES;
    self.paused = YES;
    self.framebufferOnly = NO;
    self.clearColor = MTLClearColorMake(0.0, 0.0, 0.0, 1.0);
    self.colorPixelFormat = MTLPixelFormatBGRA8Unorm;
    self.delegate = self;
    self.preferredFramesPerSecond = 60;

    if (device) {
        self.renderCommandQueue = [device newCommandQueue];
        self.pipelineState = SKIPImmersivePreviewPipelineState(device);
        self.samplerState = SKIPImmersivePreviewSamplerState(device);
        self.rendererReady = (self.renderCommandQueue != nil &&
                              self.pipelineState != nil &&
                              self.samplerState != nil);
    } else {
        self.rendererReady = NO;
    }

    NSImageView *cpuFallbackView = [[NSImageView alloc] initWithFrame:NSZeroRect];
    cpuFallbackView.translatesAutoresizingMaskIntoConstraints = NO;
    cpuFallbackView.imageScaling = NSImageScaleProportionallyUpOrDown;
    cpuFallbackView.wantsLayer = YES;
    cpuFallbackView.layer.backgroundColor = NSColor.blackColor.CGColor;
    cpuFallbackView.hidden = self.rendererReady;
    self.cpuFallbackView = cpuFallbackView;
    [self addSubview:cpuFallbackView];
    [NSLayoutConstraint activateConstraints:@[
        [cpuFallbackView.topAnchor constraintEqualToAnchor:self.topAnchor],
        [cpuFallbackView.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
        [cpuFallbackView.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
        [cpuFallbackView.bottomAnchor constraintEqualToAnchor:self.bottomAnchor],
    ]];

    [self resetRendererPerformanceCounters];
    return self;
}

- (BOOL)acceptsFirstResponder {
    return YES;
}

- (void)clearRenderer {
    [self waitForInFlightRendering];
    self.leftTexture = nil;
    self.rightTexture = nil;
    self.uploadedLeftData = nil;
    self.uploadedRightData = nil;
    self.cpuFallbackView.image = nil;
    self.uploadedWidth = 0;
    self.uploadedHeight = 0;
    [self setNeedsDisplay:YES];
}

- (void)waitForInFlightRendering {
    id<MTLCommandBuffer> commandBuffer = self.inFlightCommandBuffer;
    if (!commandBuffer) return;
    if (commandBuffer.status < MTLCommandBufferStatusCompleted) {
        [commandBuffer waitUntilCompleted];
    }
    self.inFlightCommandBuffer = nil;
}

- (void)resetRendererPerformanceCounters {
    self.syncRequestCount = 0;
    self.textureUploadCount = 0;
    self.uploadedByteCount = 0;
    self.lastTextureUploadMs = 0.0;
    self.totalTextureUploadMs = 0.0;
    self.maxTextureUploadMs = 0.0;
    self.drawCount = 0;
    self.lastDrawDurationMs = 0.0;
    self.totalDrawDurationMs = 0.0;
    self.maxDrawDurationMs = 0.0;
    self.lastDrawTimestamp = 0.0;
    self.lastDrawIntervalMs = 0.0;
    self.totalDrawIntervalMs = 0.0;
    self.maxDrawIntervalMs = 0.0;
    self.drawIntervalSamples = 0;
    self.rollingDrawFPS = 0.0;
    self.rollingWindowStart = 0.0;
    self.rollingWindowDrawCount = 0;
    self.pendingRenderToken = 0;
    self.pendingRenderRequestedAt = 0.0;
    self.lastPresentedRenderToken = 0;
    self.lastRequestLatencyMs = 0.0;
    self.totalRequestLatencyMs = 0.0;
    self.maxRequestLatencyMs = 0.0;
    self.requestLatencySamples = 0;
}

- (NSDictionary *)rendererPerformanceSnapshot {
    double avgDrawMs = self.drawCount > 0 ? (self.totalDrawDurationMs / (double)self.drawCount) : 0.0;
    double avgUploadMs = self.textureUploadCount > 0 ? (self.totalTextureUploadMs / (double)self.textureUploadCount) : 0.0;
    double avgDrawIntervalMs = self.drawIntervalSamples > 0 ? (self.totalDrawIntervalMs / (double)self.drawIntervalSamples) : 0.0;
    double avgLatencyMs = self.requestLatencySamples > 0 ? (self.totalRequestLatencyMs / (double)self.requestLatencySamples) : 0.0;
    CGSize drawableSize = self.drawableSize;
    return @{
        @"renderer": self.rendererReady ? @"metal" : @"cpu_fallback",
        @"rendererReady": @(self.rendererReady),
        @"deviceAvailable": @(self.device != nil),
        @"commandQueueReady": @(self.renderCommandQueue != nil),
        @"pipelineReady": @(self.pipelineState != nil),
        @"pipelineError": SKIPImmersivePreviewMetalPipelineError() ?: @"",
        @"samplerReady": @(self.samplerState != nil),
        @"layerClass": NSStringFromClass([self.layer class]) ?: @"",
        @"drawableWidth": @(drawableSize.width),
        @"drawableHeight": @(drawableSize.height),
        @"syncRequests": @(self.syncRequestCount),
        @"textureUploads": @(self.textureUploadCount),
        @"uploadedBytes": @(self.uploadedByteCount),
        @"lastTextureUploadMs": @(self.lastTextureUploadMs),
        @"avgTextureUploadMs": @(avgUploadMs),
        @"maxTextureUploadMs": @(self.maxTextureUploadMs),
        @"drawCount": @(self.drawCount),
        @"lastDrawMs": @(self.lastDrawDurationMs),
        @"avgDrawMs": @(avgDrawMs),
        @"maxDrawMs": @(self.maxDrawDurationMs),
        @"lastDrawIntervalMs": @(self.lastDrawIntervalMs),
        @"avgDrawIntervalMs": @(avgDrawIntervalMs),
        @"maxDrawIntervalMs": @(self.maxDrawIntervalMs),
        @"recentDrawFPS": @(self.rollingDrawFPS),
        @"lastRequestLatencyMs": @(self.lastRequestLatencyMs),
        @"avgRequestLatencyMs": @(avgLatencyMs),
        @"maxRequestLatencyMs": @(self.maxRequestLatencyMs),
    };
}

- (void)setImage:(NSImage *)image {
    _image = image;
    if (self.rendererReady) return;
    self.cpuFallbackView.hidden = NO;
    self.cpuFallbackView.image = image;
}

- (id<MTLTexture>)newTextureForWidth:(size_t)width height:(size_t)height {
    if (!self.device || width == 0 || height == 0) return nil;
    MTLTextureDescriptor *descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                           width:width
                                                                                          height:height
                                                                                       mipmapped:NO];
    descriptor.usage = MTLTextureUsageShaderRead;
    descriptor.storageMode = MTLStorageModeManaged;
    return [self.device newTextureWithDescriptor:descriptor];
}

- (void)uploadTextureIfNeeded:(id<MTLTexture> __strong *)texturePtr
                         data:(NSData *)data
                        width:(size_t)width
                       height:(size_t)height {
    if (!texturePtr || !data || width == 0 || height == 0) return;
    if (width > SIZE_MAX / 4 || height > SIZE_MAX / (width * 4)) {
        SpliceKit_log(@"[ImmersivePreview] Refusing texture upload with overflow dimensions %zux%zu", width, height);
        return;
    }
    NSUInteger bytesPerRow = (NSUInteger)width * 4;
    NSUInteger requiredBytes = bytesPerRow * (NSUInteger)height;
    if (data.length < requiredBytes) {
        SpliceKit_log(@"[ImmersivePreview] Refusing short texture upload %lu < %lu for %zux%zu",
                      (unsigned long)data.length,
                      (unsigned long)requiredBytes,
                      width,
                      height);
        return;
    }
    id<MTLTexture> texture = *texturePtr;
    if (!texture || texture.width != width || texture.height != height) {
        texture = [self newTextureForWidth:width height:height];
        *texturePtr = texture;
    }
    if (!texture) return;

    MTLRegion region = MTLRegionMake2D(0, 0, width, height);
    [texture replaceRegion:region mipmapLevel:0 withBytes:data.bytes bytesPerRow:bytesPerRow];
}

- (void)syncFromBackend {
    if (![NSThread isMainThread]) {
        SpliceKit_executeOnMainThread(^{ [self syncFromBackend]; });
        return;
    }
    if (!self.rendererReady || !self.backend) return;

    self.syncRequestCount += 1;
    NSDictionary *state = [self.backend metalRenderStateSnapshot];
    NSData *leftData = [state[@"leftData"] isKindOfClass:[NSData class]] ? state[@"leftData"] : nil;
    NSData *rightData = [state[@"rightData"] isKindOfClass:[NSData class]] ? state[@"rightData"] : nil;
    size_t width = [state[@"decodedWidth"] respondsToSelector:@selector(unsignedIntegerValue)] ? [state[@"decodedWidth"] unsignedIntegerValue] : 0;
    size_t height = [state[@"decodedHeight"] respondsToSelector:@selector(unsignedIntegerValue)] ? [state[@"decodedHeight"] unsignedIntegerValue] : 0;

    if (!leftData || !rightData || width == 0 || height == 0) {
        [self clearRenderer];
        return;
    }

    BOOL needsTextureUpload = (self.uploadedLeftData != leftData ||
                               self.uploadedRightData != rightData ||
                               self.uploadedWidth != width ||
                               self.uploadedHeight != height);
    if (needsTextureUpload) {
        CFTimeInterval uploadStart = SKIPNow();
        [self uploadTextureIfNeeded:&_leftTexture data:leftData width:width height:height];
        [self uploadTextureIfNeeded:&_rightTexture data:rightData width:width height:height];
        double uploadMs = (SKIPNow() - uploadStart) * 1000.0;
        self.textureUploadCount += 1;
        self.lastTextureUploadMs = uploadMs;
        self.totalTextureUploadMs += uploadMs;
        self.maxTextureUploadMs = MAX(self.maxTextureUploadMs, uploadMs);
        self.uploadedByteCount += (leftData.length + rightData.length);
        self.uploadedLeftData = leftData;
        self.uploadedRightData = rightData;
        self.uploadedWidth = width;
        self.uploadedHeight = height;
    }

    NSString *eyeModeIdentifier = [state[@"eyeMode"] isKindOfClass:[NSString class]] ? state[@"eyeMode"] : @"hero";
    NSString *viewModeIdentifier = [state[@"viewMode"] isKindOfClass:[NSString class]] ? state[@"viewMode"] : @"viewport";

    SKIPImmersivePreviewMetalUniforms uniforms = {0};
    CGSize drawableSize = self.drawableSize;
    uniforms.drawableWidth = (uint32_t)MAX(1.0, drawableSize.width);
    uniforms.drawableHeight = (uint32_t)MAX(1.0, drawableSize.height);
    uniforms.sourceWidth = (uint32_t)width;
    uniforms.sourceHeight = (uint32_t)height;
    uniforms.heroEyeIndex = [state[@"heroEyeIndex"] respondsToSelector:@selector(unsignedIntValue)] ? [state[@"heroEyeIndex"] unsignedIntValue] : 1;
    uniforms.yawRadians = ((float)[state[@"yaw"] doubleValue]) * (float)M_PI / 180.0f;
    uniforms.pitchRadians = ((float)[state[@"pitch"] doubleValue]) * (float)M_PI / 180.0f;
    uniforms.fovRadians = ((float)[state[@"fov"] doubleValue]) * (float)M_PI / 180.0f;
    uniforms.gapFraction = 0.02f;
    if ([eyeModeIdentifier isEqualToString:@"left"]) {
        uniforms.eyeMode = SKIPImmersivePreviewEyeModeLeft;
    } else if ([eyeModeIdentifier isEqualToString:@"right"]) {
        uniforms.eyeMode = SKIPImmersivePreviewEyeModeRight;
    } else if ([eyeModeIdentifier isEqualToString:@"stereo"]) {
        uniforms.eyeMode = SKIPImmersivePreviewEyeModeStereo;
    } else {
        uniforms.eyeMode = SKIPImmersivePreviewEyeModeHero;
    }
    if ([viewModeIdentifier isEqualToString:@"lens"]) {
        uniforms.viewMode = SKIPImmersivePreviewViewModeLens;
    } else if ([viewModeIdentifier isEqualToString:@"latlong"]) {
        uniforms.viewMode = SKIPImmersivePreviewViewModeLatLong;
    } else {
        uniforms.viewMode = SKIPImmersivePreviewViewModeViewport;
    }
    self.uniforms = uniforms;
    self.pendingRenderToken = [state[@"renderRequestToken"] respondsToSelector:@selector(unsignedLongLongValue)] ? [state[@"renderRequestToken"] unsignedLongLongValue] : 0;
    self.pendingRenderRequestedAt = [state[@"renderRequestedAt"] respondsToSelector:@selector(doubleValue)] ? [state[@"renderRequestedAt"] doubleValue] : 0.0;
    [self setNeedsDisplay:YES];
    [self draw];
    [self.backend logPerformanceIfNeeded];
}

- (void)mouseDown:(NSEvent *)event {
    self.dragging = YES;
    self.lastDragPoint = [self convertPoint:event.locationInWindow fromView:nil];
    [self.window makeFirstResponder:self];
}

- (void)mouseDragged:(NSEvent *)event {
    if (!self.dragging) {
        [super mouseDragged:event];
        return;
    }
    NSPoint point = [self convertPoint:event.locationInWindow fromView:nil];
    NSPoint delta = NSMakePoint(point.x - self.lastDragPoint.x, point.y - self.lastDragPoint.y);
    self.lastDragPoint = point;
    if (self.dragHandler) self.dragHandler(delta, NO);
}

- (void)mouseUp:(NSEvent *)event {
    if (self.dragging && self.dragHandler) self.dragHandler(NSZeroPoint, YES);
    self.dragging = NO;
    [super mouseUp:event];
}

- (void)scrollWheel:(NSEvent *)event {
    if (self.scrollHandler) {
        self.scrollHandler(event.scrollingDeltaY);
        return;
    }
    [super scrollWheel:event];
}

- (void)drawInMTKView:(MTKView *)view {
    if (!self.rendererReady || !self.leftTexture || !self.rightTexture) return;
    CFTimeInterval drawStart = SKIPNow();
    id<CAMetalDrawable> drawable = view.currentDrawable;
    if (!drawable) return;

    MTLRenderPassDescriptor *passDescriptor = view.currentRenderPassDescriptor;
    if (!passDescriptor) return;

    id<MTLCommandBuffer> commandBuffer = [self.renderCommandQueue commandBuffer];
    if (!commandBuffer) return;

    id<MTLRenderCommandEncoder> encoder = [commandBuffer renderCommandEncoderWithDescriptor:passDescriptor];
    if (!encoder) return;

    [encoder setRenderPipelineState:self.pipelineState];
    [encoder setFragmentBytes:&_uniforms length:sizeof(_uniforms) atIndex:0];
    [encoder setFragmentTexture:self.leftTexture atIndex:0];
    [encoder setFragmentTexture:self.rightTexture atIndex:1];
    [encoder setFragmentSamplerState:self.samplerState atIndex:0];
    [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
    [encoder endEncoding];

    [commandBuffer presentDrawable:drawable];
    self.inFlightCommandBuffer = commandBuffer;
    __weak SKIPInteractiveImageView *weakSelf = self;
    [commandBuffer addCompletedHandler:^(id<MTLCommandBuffer> completedBuffer) {
        dispatch_async(dispatch_get_main_queue(), ^{
            SKIPInteractiveImageView *strongSelf = weakSelf;
            if (strongSelf.inFlightCommandBuffer == completedBuffer) {
                strongSelf.inFlightCommandBuffer = nil;
            }
        });
    }];
    [commandBuffer commit];

    CFTimeInterval drawEnd = SKIPNow();
    double drawMs = (drawEnd - drawStart) * 1000.0;
    self.drawCount += 1;
    self.lastDrawDurationMs = drawMs;
    self.totalDrawDurationMs += drawMs;
    self.maxDrawDurationMs = MAX(self.maxDrawDurationMs, drawMs);

    if (self.lastDrawTimestamp > 0.0) {
        double intervalMs = (drawStart - self.lastDrawTimestamp) * 1000.0;
        self.lastDrawIntervalMs = intervalMs;
        self.totalDrawIntervalMs += intervalMs;
        self.maxDrawIntervalMs = MAX(self.maxDrawIntervalMs, intervalMs);
        self.drawIntervalSamples += 1;
    }
    self.lastDrawTimestamp = drawStart;

    if (self.rollingWindowStart <= 0.0 || (drawStart - self.rollingWindowStart) >= 1.0) {
        double windowDuration = MAX(drawStart - self.rollingWindowStart, 0.001);
        self.rollingDrawFPS = self.rollingWindowStart > 0.0
            ? ((double)self.rollingWindowDrawCount / windowDuration)
            : 1.0;
        self.rollingWindowStart = drawStart;
        self.rollingWindowDrawCount = 1;
    } else {
        self.rollingWindowDrawCount += 1;
        self.rollingDrawFPS = (double)self.rollingWindowDrawCount / MAX(drawStart - self.rollingWindowStart, 0.001);
    }

    if (self.pendingRenderToken > 0 && self.pendingRenderToken != self.lastPresentedRenderToken) {
        self.lastPresentedRenderToken = self.pendingRenderToken;
        if (self.pendingRenderRequestedAt > 0.0) {
            double latencyMs = (drawStart - self.pendingRenderRequestedAt) * 1000.0;
            self.lastRequestLatencyMs = latencyMs;
            self.totalRequestLatencyMs += latencyMs;
            self.maxRequestLatencyMs = MAX(self.maxRequestLatencyMs, latencyMs);
            self.requestLatencySamples += 1;
        }
    }

    [self.backend logPerformanceIfNeeded];
}

- (void)mtkView:(MTKView *)view drawableSizeWillChange:(CGSize)size {
    [self setNeedsDisplay:YES];
}

@end
