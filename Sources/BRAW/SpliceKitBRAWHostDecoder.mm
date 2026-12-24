//
//  SpliceKitBRAWHostDecoder.mm
//  Runs SDK jobs on the host, caches open clips, and serves frame, audio, and clip metadata requests.
//

#import "SpliceKitBRAWInternal.h"

#if SPLICEKIT_HAS_BRAW_SDK

static int kSpliceKitBRAWWorkQueueSpecificKey = 0;
static void SpliceKitBRAWHostInvalidateEntry(NSString *path);

static BOOL SpliceKitBRAWDecodePerfLoggingEnabled(void) {
    static BOOL enabled;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        const char *env = getenv("SPLICEKIT_BRAW_DECODE_PERF_LOG");
        if (env) {
            enabled = (env[0] == '1' || env[0] == 'y' || env[0] == 'Y');
            return;
        }
        enabled = SpliceKitBRAWBoolDefault(@"SpliceKitBRAWDecodePerfLogging", NO);
    });
    return enabled;
}

namespace {

struct SpliceKitBRAWHostDecodeContext {
    std::mutex mutex;
    std::condition_variable cv;
    bool finished { false };
    HRESULT readResult { E_FAIL };
    HRESULT processResult { E_FAIL };
    std::string error;
    std::vector<uint8_t> bytes;
    uint32_t width { 0 };
    uint32_t height { 0 };
    uint32_t resourceSizeBytes { 0 };
    BlackmagicRawResolutionScale scale { blackmagicRawResolutionScaleHalf };
    BlackmagicRawResourceFormat format { blackmagicRawResourceFormatRGBAU8 };
    bool remapImmersiveFisheyeToEquirect { false };
    double fisheyeHalfFovRadians { M_PI_2 };
    double fisheyeLensRadiusScale { 1.0 };

    // Zero-copy Metal target: if set, ProcessComplete blits the SDK's MTLBuffer
    // directly into this CVPixelBuffer's IOSurface-backed MTLTexture instead of
    // copying bytes through CPU memory.
    CVPixelBufferRef destPixelBuffer { nullptr };
    CFDictionaryRef rawSettings { nullptr };
    IBlackmagicRawClipProcessingAttributes *clipProcessingAttributes { nullptr };
};

class SpliceKitBRAWHostDecodeCallback : public IBlackmagicRawCallback {
public:
    void Bind(SpliceKitBRAWHostDecodeContext *ctx) {
        std::lock_guard<std::mutex> lock(_mutex);
        _context = ctx;
    }
    void Unbind() {
        std::lock_guard<std::mutex> lock(_mutex);
        _context = nullptr;
    }

    // Order matches braw.probe / the subprocess helper: vtable work on
    // frame/processedImage FIRST, then release job. Releasing the job before
    // reading the processedImage can tear it down under our feet.
    void ReadComplete(IBlackmagicRawJob *job, HRESULT result, IBlackmagicRawFrame *frame) override {
        SpliceKitBRAWHostDecodeContext *ctx = Snapshot();
        if (ctx) {
            std::lock_guard<std::mutex> lock(ctx->mutex);
            ctx->readResult = result;
        }

        if (result == S_OK && frame && ctx) {
            frame->SetResolutionScale(ctx->scale);
            frame->SetResourceFormat(ctx->format);
            IBlackmagicRawFrameProcessingAttributes *frameProcessingAttributes =
                SpliceKitBRAWCreateFrameProcessingOverride(frame, ctx->rawSettings, nil);
            IBlackmagicRawJob *decodeJob = nullptr;
            HRESULT hr = frame->CreateJobDecodeAndProcessFrame(ctx->clipProcessingAttributes,
                                                               frameProcessingAttributes,
                                                               &decodeJob);
            if (frameProcessingAttributes) {
                frameProcessingAttributes->Release();
            }
            if (hr == S_OK && decodeJob) {
                hr = decodeJob->Submit();
                if (hr != S_OK) {
                    decodeJob->Release();
                    Fail(ctx, "Decode job submit failed", hr);
                }
            } else {
                if (decodeJob) decodeJob->Release();
                Fail(ctx, "CreateJobDecodeAndProcessFrame failed", hr);
            }
        } else if (ctx && result != S_OK) {
            Fail(ctx, "ReadComplete failed", result);
        }

        if (job) job->Release();
    }

    void DecodeComplete(IBlackmagicRawJob *job, HRESULT) override {
        if (job) job->Release();
    }

    void ProcessComplete(IBlackmagicRawJob *job, HRESULT result, IBlackmagicRawProcessedImage *processedImage) override {
        SpliceKitBRAWHostDecodeContext *ctx = Snapshot();
        if (ctx) {
            uint32_t w = 0, h = 0, sz = 0;
            void *resource = nullptr;
            BlackmagicRawResourceType resourceType = blackmagicRawResourceTypeBufferCPU;
            if (result == S_OK && processedImage) {
                processedImage->GetWidth(&w);
                processedImage->GetHeight(&h);
                processedImage->GetResourceSizeBytes(&sz);
                processedImage->GetResourceType(&resourceType);
                processedImage->GetResource(&resource);
            }

            std::unique_lock<std::mutex> lock(ctx->mutex);
            ctx->processResult = result;
            ctx->width = w;
            ctx->height = h;
            ctx->resourceSizeBytes = sz;

            if (result != S_OK) {
                ctx->error = "ProcessComplete returned failure";
            } else if (!resource || sz == 0 || sz > 2u * 1024u * 1024u * 1024u || w == 0 || h == 0) {
                // Upper bound raised from 512 MB to 2 GB: URSA Cine Immersive
                // decodes to 17520x8040 BGRA8 = 563 MB per frame, which was
                // triggering a spurious "invalid resource" rejection. 2 GB
                // still catches a genuinely corrupt size report without
                // false-positing on high-res immersive formats.
                ctx->error = "ProcessComplete returned invalid resource";
            } else if (resourceType == blackmagicRawResourceTypeBufferCPU) {
                const uint8_t *bytes = static_cast<const uint8_t *>(resource);
                if (ctx->destPixelBuffer) {
                    lock.unlock();
                    std::string cpuError;
                    bool cpuOK = ctx->remapImmersiveFisheyeToEquirect
                        ? SpliceKitBRAWRemapCPUFisheyeToEquirect(bytes,
                                                                 w,
                                                                 h,
                                                                 ctx->destPixelBuffer,
                                                                 ctx->fisheyeHalfFovRadians,
                                                                 ctx->fisheyeLensRadiusScale,
                                                                 cpuError)
                        : SpliceKitBRAWCopyBGRABytesToPixelBuffer(bytes, w, h, ctx->destPixelBuffer, cpuError);
                    lock.lock();
                    if (!cpuOK) ctx->error = cpuError.empty() ? "CPU pixel buffer copy failed" : cpuError;
                } else {
                    try {
                        ctx->bytes.assign(bytes, bytes + sz);
                    } catch (...) {
                        ctx->error = "failed to copy CPU bytes";
                    }
                }
            } else if (resourceType == blackmagicRawResourceTypeBufferMetal) {
                // Drop the lock while encoding/waiting on the GPU blit — we don't
                // need ctx->mutex for any of it, and holding it would block a
                // parallel decode that's waiting on the condition variable.
                lock.unlock();

                id<MTLBuffer> srcBuffer = (__bridge id<MTLBuffer>)resource;
                std::string blitError;
                bool blitOK = false;

                if (ctx->destPixelBuffer) {
                    blitOK = ctx->remapImmersiveFisheyeToEquirect
                        ? EncodeMetalFisheyeToEquirect(srcBuffer,
                                                       w,
                                                       h,
                                                       ctx->destPixelBuffer,
                                                       ctx->fisheyeHalfFovRadians,
                                                       ctx->fisheyeLensRadiusScale,
                                                       blitError)
                        : EncodeMetalBlit(srcBuffer, w, h, ctx->destPixelBuffer, blitError);
                } else {
                    // Bytes API fallback — copy MTLBuffer.contents into the vector.
                    // Shared-storage MTLBuffers are CPU-visible immediately after
                    // GPU work completes; the callback fires after that.
                    const void *contents = srcBuffer ? [srcBuffer contents] : nullptr;
                    if (contents) {
                        const uint8_t *bytes = static_cast<const uint8_t *>(contents);
                        try {
                            std::lock_guard<std::mutex> l2(ctx->mutex);
                            ctx->bytes.assign(bytes, bytes + sz);
                            blitOK = true;
                        } catch (...) {
                            blitError = "failed to copy Metal buffer bytes";
                        }
                    } else {
                        blitError = "MTLBuffer contents null";
                    }
                }

                lock.lock();
                if (!blitOK) ctx->error = blitError.empty() ? "Metal blit failed" : blitError;
            } else {
                ctx->error = "ProcessComplete returned unsupported resource type";
            }
            ctx->finished = true;
            ctx->cv.notify_all();
        }

        if (job) job->Release();
    }

    static bool EncodeMetalBlit(id<MTLBuffer> srcBuffer,
                                uint32_t w, uint32_t h,
                                CVPixelBufferRef destPixelBuffer,
                                std::string &errorOut) {
        if (!srcBuffer) { errorOut = "MTLBuffer null"; return false; }
        if (!destPixelBuffer) { errorOut = "dest CVPixelBuffer null"; return false; }

        CVMetalTextureCacheRef cache = SpliceKitBRAWMetalTextureCache();
        id<MTLCommandQueue> queue = SpliceKitBRAWMetalCommandQueue();
        if (!cache || !queue) {
            errorOut = "Metal cache/queue unavailable";
            return false;
        }

        CVMetalTextureRef textureRef = nullptr;
        CVReturn cvr = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault, cache, destPixelBuffer, nullptr,
            MTLPixelFormatBGRA8Unorm, w, h, 0, &textureRef);
        if (cvr != kCVReturnSuccess || !textureRef) {
            errorOut = [NSString stringWithFormat:@"CVMetalTextureCacheCreateTextureFromImage cvr=%d", cvr].UTF8String;
            if (textureRef) CFRelease(textureRef);
            return false;
        }

        id<MTLTexture> dstTexture = CVMetalTextureGetTexture(textureRef);
        if (!dstTexture) {
            errorOut = "CVMetalTextureGetTexture returned null";
            CFRelease(textureRef);
            return false;
        }

        @autoreleasepool {
            id<MTLCommandBuffer> cmdBuffer = [queue commandBuffer];
            id<MTLBlitCommandEncoder> blit = [cmdBuffer blitCommandEncoder];
            [blit copyFromBuffer:srcBuffer
                    sourceOffset:0
               sourceBytesPerRow:(NSUInteger)w * 4
             sourceBytesPerImage:(NSUInteger)w * (NSUInteger)h * 4
                      sourceSize:MTLSizeMake(w, h, 1)
                       toTexture:dstTexture
                destinationSlice:0
                destinationLevel:0
               destinationOrigin:MTLOriginMake(0, 0, 0)];
            [blit endEncoding];
            [cmdBuffer commit];
            [cmdBuffer waitUntilCompleted];
            if (cmdBuffer.error) {
                errorOut = cmdBuffer.error.localizedDescription.UTF8String;
                CFRelease(textureRef);
                return false;
            }
        }

        CFRelease(textureRef);
        return true;
    }

    static bool EncodeMetalFisheyeToEquirect(id<MTLBuffer> srcBuffer,
                                             uint32_t sourceWidth,
                                             uint32_t sourceHeight,
                                             CVPixelBufferRef destPixelBuffer,
                                             double halfFovRadians,
                                             double lensRadiusScale,
                                             std::string &errorOut) {
        if (!srcBuffer) { errorOut = "MTLBuffer null"; return false; }
        if (!destPixelBuffer) { errorOut = "dest CVPixelBuffer null"; return false; }

        CVMetalTextureCacheRef cache = SpliceKitBRAWMetalTextureCache();
        id<MTLCommandQueue> queue = SpliceKitBRAWMetalCommandQueue();
        if (!cache || !queue) {
            errorOut = "Metal cache/queue unavailable";
            return false;
        }

        uint32_t destWidth = (uint32_t)CVPixelBufferGetWidth(destPixelBuffer);
        uint32_t destHeight = (uint32_t)CVPixelBufferGetHeight(destPixelBuffer);
        if (destWidth == 0 || destHeight == 0) {
            errorOut = "dest CVPixelBuffer has zero dimensions";
            return false;
        }

        std::string pipelineError;
        id<MTLComputePipelineState> pipeline = SpliceKitBRAWFisheyeEquirectPipeline(pipelineError);
        if (!pipeline) {
            errorOut = pipelineError.empty() ? "fisheye pipeline unavailable" : pipelineError;
            return false;
        }

        CVMetalTextureRef textureRef = nullptr;
        CVReturn cvr = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault, cache, destPixelBuffer, nullptr,
            MTLPixelFormatBGRA8Unorm, destWidth, destHeight, 0, &textureRef);
        if (cvr != kCVReturnSuccess || !textureRef) {
            errorOut = [NSString stringWithFormat:@"CVMetalTextureCacheCreateTextureFromImage cvr=%d", cvr].UTF8String;
            if (textureRef) CFRelease(textureRef);
            return false;
        }

        id<MTLTexture> dstTexture = CVMetalTextureGetTexture(textureRef);
        if (!dstTexture) {
            errorOut = "CVMetalTextureGetTexture returned null";
            CFRelease(textureRef);
            return false;
        }

        SpliceKitBRAWFisheyeEquirectParams params = {};
        params.sourceWidth = sourceWidth;
        params.sourceHeight = sourceHeight;
        params.destWidth = destWidth;
        params.destHeight = destHeight;
        params.halfFovRadians = (float)halfFovRadians;
        params.lensRadiusScale = (float)MIN(1.0, MAX(0.35, lensRadiusScale));

        @autoreleasepool {
            id<MTLCommandBuffer> cmdBuffer = [queue commandBuffer];
            id<MTLComputeCommandEncoder> compute = [cmdBuffer computeCommandEncoder];
            [compute setComputePipelineState:pipeline];
            [compute setBuffer:srcBuffer offset:0 atIndex:0];
            [compute setBytes:&params length:sizeof(params) atIndex:1];
            [compute setTexture:dstTexture atIndex:0];

            MTLSize gridSize = MTLSizeMake(destWidth, destHeight, 1);
            NSUInteger threadWidth = MIN((NSUInteger)16, pipeline.threadExecutionWidth);
            NSUInteger threadHeight = MAX((NSUInteger)1, MIN((NSUInteger)16, pipeline.maxTotalThreadsPerThreadgroup / MAX((NSUInteger)1, threadWidth)));
            MTLSize threadgroupSize = MTLSizeMake(threadWidth, threadHeight, 1);
            [compute dispatchThreads:gridSize threadsPerThreadgroup:threadgroupSize];
            [compute endEncoding];
            [cmdBuffer commit];
            [cmdBuffer waitUntilCompleted];
            if (cmdBuffer.error) {
                errorOut = cmdBuffer.error.localizedDescription.UTF8String;
                CFRelease(textureRef);
                return false;
            }
        }

        CFRelease(textureRef);
        return true;
    }

    void TrimProgress(IBlackmagicRawJob *, float) override {}
    void TrimComplete(IBlackmagicRawJob *, HRESULT) override {}
    void SidecarMetadataParseWarning(IBlackmagicRawClip *, CFStringRef, uint32_t, CFStringRef) override {}
    void SidecarMetadataParseError(IBlackmagicRawClip *, CFStringRef, uint32_t, CFStringRef) override {}
    void PreparePipelineComplete(void *, HRESULT) override {}

    HRESULT STDMETHODCALLTYPE QueryInterface(REFIID, LPVOID *) override { return E_NOINTERFACE; }
    ULONG STDMETHODCALLTYPE AddRef(void) override { return 1; }
    ULONG STDMETHODCALLTYPE Release(void) override { return 1; }

private:
    SpliceKitBRAWHostDecodeContext *Snapshot() {
        std::lock_guard<std::mutex> lock(_mutex);
        return _context;
    }
    void Fail(SpliceKitBRAWHostDecodeContext *ctx, const char *msg, HRESULT hr) {
        std::lock_guard<std::mutex> lock(ctx->mutex);
        ctx->error = msg;
        ctx->processResult = hr;
        ctx->finished = true;
        ctx->cv.notify_all();
    }

    std::mutex _mutex;
    SpliceKitBRAWHostDecodeContext *_context { nullptr };
};

struct SpliceKitBRAWHostClipEntry {
    IBlackmagicRawFactory *factory { nullptr };
    IBlackmagicRaw *codec { nullptr };
    IBlackmagicRawConfiguration *config { nullptr };
    IBlackmagicRawClip *clip { nullptr };
    IBlackmagicRawClipAudio *audioClip { nullptr };
    // Optional — populated via QueryInterface when the clip is a
    // DJI/URSA Cine stereoscopic/immersive BRAW. Lets the per-eye decode
    // path use CreateJobImmersiveReadFrame(trackLeft | trackRight, …).
    IBlackmagicRawClipImmersiveVideo *immersiveClip { nullptr };
    SpliceKitBRAWHostDecodeCallback *callback { nullptr };
    NSString *path { nil };
};

static NSLock *SpliceKitBRAWHostClipLock() {
    static NSLock *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [[NSLock alloc] init]; });
    return lock;
}

static NSMutableDictionary<NSString *, NSValue *> *SpliceKitBRAWHostClipMap() {
    static NSMutableDictionary *map;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ map = [NSMutableDictionary dictionary]; });
    return map;
}

static SpliceKitBRAWHostClipEntry *SpliceKitBRAWHostAcquireEntry(NSString *path, std::string &error) {
    if (path.length == 0) {
        error = "empty path";
        return nullptr;
    }
    [SpliceKitBRAWHostClipLock() lock];
    NSValue *boxed = SpliceKitBRAWHostClipMap()[path];
    [SpliceKitBRAWHostClipLock() unlock];
    if (boxed) {
        return static_cast<SpliceKitBRAWHostClipEntry *>([boxed pointerValue]);
    }

    // Open fresh — this mirrors the probe's flow that decodes successfully.
    NSString *frameworkBinary = nil;
    NSString *frameworkLoadPath = nil;
    NSString *loadErr = nil;
    IBlackmagicRawFactory *factory = SpliceKitBRAWCreateFactory(&frameworkBinary, &frameworkLoadPath, &loadErr);
    if (!factory) {
        error = loadErr ? loadErr.UTF8String : "factory creation failed";
        return nullptr;
    }

    IBlackmagicRaw *codec = nullptr;
    HRESULT hr = factory->CreateCodec(&codec);
    if (hr != S_OK || !codec) {
        factory->Release();
        error = "CreateCodec failed";
        return nullptr;
    }

    // Prefer the Metal pipeline when available — decode happens on GPU and the
    // resulting MTLBuffer can be GPU-blitted into the destination CVPixelBuffer's
    // IOSurface without any CPU-visible copy. Fall back to CPU if Metal isn't
    // supported on the device (unlikely on modern Apple Silicon Macs).
    IBlackmagicRawConfiguration *config = nullptr;
    bool usingMetal = false;
    if (codec->QueryInterface(IID_IBlackmagicRawConfiguration, (LPVOID *)&config) == S_OK && config) {
        id<MTLDevice> device = SpliceKitBRAWMetalDevice();
        id<MTLCommandQueue> queue = SpliceKitBRAWMetalCommandQueue();
        bool metalSupported = false;
        if (device && queue) {
            config->IsPipelineSupported(blackmagicRawPipelineMetal, &metalSupported);
            if (metalSupported) {
                HRESULT hr = config->SetPipeline(blackmagicRawPipelineMetal,
                                                 (__bridge void *)device,
                                                 (__bridge void *)queue);
                if (hr == S_OK) {
                    usingMetal = true;
                    SpliceKitBRAWTrace(@"[host-decode] using Metal pipeline");
                } else {
                    SpliceKitBRAWTrace([NSString stringWithFormat:
                        @"[host-decode] Metal SetPipeline failed hr=0x%08X; falling back to CPU",
                        (uint32_t)hr]);
                }
            }
        }
        if (!usingMetal) {
            config->SetPipeline(blackmagicRawPipelineCPU, nullptr, nullptr);
            uint32_t cpuCount = (uint32_t)std::max(1, (int)[NSProcessInfo processInfo].activeProcessorCount - 1);
            config->SetCPUThreads(cpuCount);
            SpliceKitBRAWTrace([NSString stringWithFormat:@"[host-decode] using CPU pipeline (%u threads)", cpuCount]);
        }
    }

    IBlackmagicRawClip *clip = nullptr;
    hr = codec->OpenClip((__bridge CFStringRef)path, &clip);
    if (hr != S_OK || !clip) {
        if (config) config->Release();
        codec->Release();
        factory->Release();
        error = "OpenClip failed";
        return nullptr;
    }

    auto *entry = new SpliceKitBRAWHostClipEntry;
    entry->factory = factory;
    entry->codec = codec;
    entry->config = config;
    entry->clip = clip;
    entry->path = [path copy];
    // Audio is optional; query and cache the interface if present.
    IBlackmagicRawClipAudio *audioClip = nullptr;
    if (clip->QueryInterface(IID_IBlackmagicRawClipAudio, (LPVOID *)&audioClip) == S_OK && audioClip) {
        entry->audioClip = audioClip;
    }
    // Immersive/stereoscopic is also optional — exposed only for DJI/URSA Cine
    // stereo BRAWs. Presence of this interface gates our per-eye decode path.
    IBlackmagicRawClipImmersiveVideo *immersiveClip = nullptr;
    if (clip->QueryInterface(IID_IBlackmagicRawClipImmersiveVideo, (LPVOID *)&immersiveClip) == S_OK && immersiveClip) {
        entry->immersiveClip = immersiveClip;
        SpliceKitBRAWTrace([NSString stringWithFormat:@"[host-decode] immersive clip detected for %@", path]);
    }
    entry->callback = new SpliceKitBRAWHostDecodeCallback();
    codec->SetCallback(entry->callback);

    [SpliceKitBRAWHostClipLock() lock];
    // Check again in case another thread inserted one in the meantime.
    NSValue *existing = SpliceKitBRAWHostClipMap()[path];
    if (existing) {
        auto *other = static_cast<SpliceKitBRAWHostClipEntry *>([existing pointerValue]);
        // Tear down the entry we just built; use the existing one.
        if (entry->immersiveClip) entry->immersiveClip->Release();
        if (entry->audioClip) entry->audioClip->Release();
        if (entry->clip) entry->clip->Release();
        if (entry->config) entry->config->Release();
        if (entry->codec) entry->codec->Release();
        if (entry->factory) entry->factory->Release();
        entry->path = nil;
        delete entry->callback;
        delete entry;
        [SpliceKitBRAWHostClipLock() unlock];
        return other;
    }
    SpliceKitBRAWHostClipMap()[path] = [NSValue valueWithPointer:entry];
    [SpliceKitBRAWHostClipLock() unlock];

    SpliceKitBRAWTrace([NSString stringWithFormat:@"[host-decode] opened clip %@", path]);
    return entry;
}

static void SpliceKitBRAWHostReleaseEntry(NSString *path) {
    if (path.length == 0) return;
    [SpliceKitBRAWHostClipLock() lock];
    NSValue *boxed = SpliceKitBRAWHostClipMap()[path];
    [SpliceKitBRAWHostClipMap() removeObjectForKey:path];
    [SpliceKitBRAWHostClipLock() unlock];
    if (!boxed) return;
    auto *entry = static_cast<SpliceKitBRAWHostClipEntry *>([boxed pointerValue]);
    if (!entry) return;
    entry->callback->Unbind();
    if (entry->codec) entry->codec->FlushJobs();
    if (entry->immersiveClip) entry->immersiveClip->Release();
    if (entry->audioClip) entry->audioClip->Release();
    if (entry->clip) entry->clip->Release();
    if (entry->config) entry->config->Release();
    if (entry->codec) entry->codec->Release();
    if (entry->factory) entry->factory->Release();
    entry->path = nil;
    delete entry->callback;
    delete entry;
    SpliceKitBRAWTrace([NSString stringWithFormat:@"[host-decode] released clip %@", path]);
}

} // namespace

// Dedicated serial queue for all BRAW SDK calls. The SDK's worker threads
// appear to be sensitive to the thread context that issues jobs — calling
// from VT worker threads triggers PAC-style failures in VTable dispatch.
// Serializing on a single queue (our own thread) produces a stable context
// that matches the one the probe uses successfully.
static dispatch_queue_t SpliceKitBRAWWorkQueue(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        queue = dispatch_queue_create("com.splicekit.braw.work", DISPATCH_QUEUE_SERIAL);
        dispatch_queue_set_specific(queue,
                                    &kSpliceKitBRAWWorkQueueSpecificKey,
                                    &kSpliceKitBRAWWorkQueueSpecificKey,
                                    NULL);
    });
    return queue;
}

static void SpliceKitBRAWHostInvalidateEntryNow(NSString *path) {
    if (path.length == 0) return;
    [SpliceKitBRAWHostClipLock() lock];
    BOOL hasEntry = (SpliceKitBRAWHostClipMap()[path] != nil);
    [SpliceKitBRAWHostClipLock() unlock];
    if (!hasEntry) return;
    SpliceKitBRAWTrace([NSString stringWithFormat:@"[host-decode] invalidating clip %@", path]);
    SpliceKitBRAWHostReleaseEntry(path);
}

static void SpliceKitBRAWHostInvalidateEntry(NSString *path) {
    if (path.length == 0) return;

    dispatch_queue_t queue = SpliceKitBRAWWorkQueue();
    NSString *pathCopy = [path copy];
    if (dispatch_get_specific(&kSpliceKitBRAWWorkQueueSpecificKey)) {
        SpliceKitBRAWHostInvalidateEntryNow(pathCopy);
        return;
    }

    dispatch_sync(queue, ^{
        SpliceKitBRAWHostInvalidateEntryNow(pathCopy);
    });
}

static bool SpliceKitBRAWRunDecodeJob(SpliceKitBRAWHostClipEntry *entry,
                                      SpliceKitBRAWHostDecodeContext &ctx,
                                      uint32_t frameIndex,
                                      int eyeIndex /* -1 = monoscopic */) {
    ctx.clipProcessingAttributes = SpliceKitBRAWCreateClipProcessingOverride(entry->codec,
                                                                             entry->clip,
                                                                             ctx.rawSettings,
                                                                             entry->path);
    auto releaseClipProcessingOverride = [&ctx]() {
        if (ctx.clipProcessingAttributes) {
            ctx.clipProcessingAttributes->Release();
            ctx.clipProcessingAttributes = nullptr;
        }
    };
    entry->callback->Bind(&ctx);

    IBlackmagicRawJob *readJob = nullptr;
    HRESULT hr = S_OK;
    // Stereo/immersive path: use CreateJobImmersiveReadFrame with the eye
    // enum when the clip exposes IBlackmagicRawClipImmersiveVideo AND the
    // caller provided an eye index. Everything else (including monoscopic
    // clips and clips where QI failed) falls through to the plain
    // CreateJobReadFrame path.
    if (eyeIndex >= 0 && entry->immersiveClip) {
        BlackmagicRawImmersiveVideoTrack track = (eyeIndex == 0)
            ? blackmagicRawImmersiveVideoTrackLeft
            : blackmagicRawImmersiveVideoTrackRight;
        hr = entry->immersiveClip->CreateJobImmersiveReadFrame(track, (uint64_t)frameIndex, &readJob);
        if (hr != S_OK || !readJob) {
            entry->callback->Unbind();
            releaseClipProcessingOverride();
            SpliceKitBRAWTrace([NSString stringWithFormat:
                @"[host-decode] CreateJobImmersiveReadFrame failed frame=%u eye=%d hr=0x%08X",
                frameIndex, eyeIndex, (uint32_t)hr]);
            return false;
        }
    } else {
        hr = entry->clip->CreateJobReadFrame(frameIndex, &readJob);
        if (hr != S_OK || !readJob) {
            entry->callback->Unbind();
            releaseClipProcessingOverride();
            SpliceKitBRAWTrace([NSString stringWithFormat:@"[host-decode] CreateJobReadFrame failed frame=%u hr=0x%08X", frameIndex, (uint32_t)hr]);
            return false;
        }
    }
    hr = readJob->Submit();
    if (hr != S_OK) {
        readJob->Release();
        entry->callback->Unbind();
        releaseClipProcessingOverride();
        return false;
    }

    entry->codec->FlushJobs();
    {
        std::unique_lock<std::mutex> lock(ctx.mutex);
        ctx.cv.wait_for(lock, std::chrono::seconds(10), [&] { return ctx.finished; });
    }
    entry->callback->Unbind();
    releaseClipProcessingOverride();

    if (ctx.processResult != S_OK) {
        SpliceKitBRAWTrace([NSString stringWithFormat:@"[host-decode] decode failed frame=%u error=%s",
                            frameIndex, ctx.error.c_str()]);
        return false;
    }
    return true;
}

static BlackmagicRawResolutionScale SpliceKitBRAWScaleForHint(uint32_t scaleHint) {
    switch (scaleHint) {
        case 0: return blackmagicRawResolutionScaleFull;
        case 1: return blackmagicRawResolutionScaleHalf;
        case 2: return blackmagicRawResolutionScaleQuarter;
        case 3: return blackmagicRawResolutionScaleEighth;
        default: return blackmagicRawResolutionScaleHalf;
    }
}

SPLICEKIT_BRAW_EXTERN_C BOOL SpliceKitBRAW_GetScaledDimensions(CFStringRef pathRef,
                                                               uint32_t scaleHint,
                                                               uint32_t *outWidth,
                                                               uint32_t *outHeight) {
    if (!pathRef || !outWidth || !outHeight) return NO;
    *outWidth = 0;
    *outHeight = 0;

    NSString *inputPath = [(__bridge NSString *)pathRef stringByStandardizingPath];
    NSString *path = SpliceKitBRAWResolveOriginalPath(inputPath);
    if (path.length == 0) return NO;

    __block BOOL ok = NO;
    dispatch_block_t work = ^{
        std::string error;
        SpliceKitBRAWHostClipEntry *entry = SpliceKitBRAWHostAcquireEntry(path, error);
        if (!entry || !entry->clip) {
            SpliceKitBRAWTrace([NSString stringWithFormat:@"[host-decode] dimension acquire failed for %@: %s",
                                path, error.c_str()]);
            return;
        }

        BlackmagicRawResolutionScale scale = SpliceKitBRAWScaleForHint(scaleHint);
        IBlackmagicRawClipResolutions *resolutions = nullptr;
        if (entry->clip->QueryInterface(IID_IBlackmagicRawClipResolutions, (LPVOID *)&resolutions) == S_OK &&
            resolutions) {
            uint32_t width = 0;
            uint32_t height = 0;
            HRESULT hr = resolutions->GetClosestResolutionForScale(scale, &width, &height);
            resolutions->Release();
            if (hr == S_OK && width > 0 && height > 0) {
                *outWidth = width;
                *outHeight = height;
                ok = YES;
                return;
            }
        }

        uint32_t probedW = 0;
        uint32_t probedH = 0;
        if (SpliceKitBRAWProbeScaledDimsForPath(path, scale, &probedW, &probedH) &&
            probedW > 0 &&
            probedH > 0) {
            *outWidth = probedW;
            *outHeight = probedH;
            ok = YES;
        }
    };

    if (dispatch_get_specific(&kSpliceKitBRAWWorkQueueSpecificKey)) {
        work();
    } else {
        dispatch_sync(SpliceKitBRAWWorkQueue(), work);
    }
    return ok;
}

// Probe the SDK at the given scale by decoding frame 0 once. Used by the
// shim path when a clip's native resolution exceeds Metal's 16384 texture
// cap and we need to know what a smaller scale actually produces. The probe
// bypasses the blit path (destPixelBuffer=nullptr) so it only pays for the
// CPU-bytes copy, not a Metal blit.
BOOL SpliceKitBRAWProbeScaledDimsForPath(NSString *path,
                                                BlackmagicRawResolutionScale scale,
                                                uint32_t *outW, uint32_t *outH) {
    std::string err;
    SpliceKitBRAWHostClipEntry *entry = SpliceKitBRAWHostAcquireEntry(path, err);
    if (!entry || !entry->clip) return NO;
    SpliceKitBRAWHostDecodeContext ctx;
    ctx.scale = scale;
    ctx.format = blackmagicRawResourceFormatBGRAU8;
    ctx.destPixelBuffer = nullptr;
    if (!SpliceKitBRAWRunDecodeJob(entry, ctx, 0, -1)) return NO;
    if (ctx.width == 0 || ctx.height == 0) return NO;
    if (outW) *outW = ctx.width;
    if (outH) *outH = ctx.height;
    return YES;
}

static BOOL SpliceKitBRAWDecodeFrameBytesOnWorkQueue(
    NSString *path,
    uint32_t frameIndex,
    uint32_t scaleHint,
    int eyeIndex,
    uint32_t formatHint,
    uint32_t *outWidth,
    uint32_t *outHeight,
    uint32_t *outSizeBytes,
    void **outBytes)
{
    std::string error;
    SpliceKitBRAWHostClipEntry *entry = SpliceKitBRAWHostAcquireEntry(path, error);
    if (!entry) {
        SpliceKitBRAWTrace([NSString stringWithFormat:@"[host-decode] acquire failed for %@: %s", path, error.c_str()]);
        return NO;
    }

    SpliceKitBRAWHostDecodeContext ctx;
    ctx.scale = SpliceKitBRAWScaleForHint(scaleHint);
    ctx.format = (formatHint == 1) ? blackmagicRawResourceFormatBGRAU8
                                    : blackmagicRawResourceFormatRGBAU8;
    ctx.rawSettings = SpliceKitBRAW_CopyRAWSettingsForPath((__bridge CFStringRef)path);

    if (!SpliceKitBRAWRunDecodeJob(entry, ctx, frameIndex, eyeIndex) || ctx.bytes.empty()) {
        if (ctx.rawSettings) CFRelease(ctx.rawSettings);
        return NO;
    }

    void *buffer = malloc(ctx.bytes.size());
    if (!buffer) {
        if (ctx.rawSettings) CFRelease(ctx.rawSettings);
        return NO;
    }
    memcpy(buffer, ctx.bytes.data(), ctx.bytes.size());
    *outWidth = ctx.width;
    *outHeight = ctx.height;
    *outSizeBytes = (uint32_t)ctx.bytes.size();
    *outBytes = buffer;
    if (ctx.rawSettings) CFRelease(ctx.rawSettings);
    return YES;
}

static BOOL SpliceKitBRAWDecodeIntoPixelBufferOnWorkQueue(
    NSString *path,
    uint32_t frameIndex,
    uint32_t scaleHint,
    int eyeIndex /* -1 = monoscopic */,
    CVPixelBufferRef destPixelBuffer,
    uint32_t *outWidth,
    uint32_t *outHeight)
{
    std::string error;
    SpliceKitBRAWHostClipEntry *entry = SpliceKitBRAWHostAcquireEntry(path, error);
    if (!entry) {
        SpliceKitBRAWTrace([NSString stringWithFormat:@"[host-decode] acquire failed for %@: %s", path, error.c_str()]);
        return NO;
    }

    SpliceKitBRAWHostDecodeContext ctx;
    BlackmagicRawResolutionScale mappedScale = blackmagicRawResolutionScaleFull;
    uint32_t mappedW = 0, mappedH = 0;
    if (SpliceKitBRAWLookupPathScale(path, &mappedScale, &mappedW, &mappedH) &&
        mappedScale != blackmagicRawResolutionScaleFull) {
        // Shim picked this scale because the clip's native res exceeds
        // Metal's 16384 texture cap; honor it so source dims match the
        // destPB dims FCP allocated from the shim's stsd.
        ctx.scale = mappedScale;
    } else {
        ctx.scale = SpliceKitBRAWScaleForHint(scaleHint);
        // Fallback for the map-empty case (shim was built in a prior launch,
        // map hasn't been repopulated yet, but the shim on disk uses
        // downscaled dims): if the clip's native res exceeds Metal's cap,
        // pick a smaller scale preemptively. Costs one GetWidth/Height query.
        if (entry && entry->clip) {
            uint32_t clipW = 0, clipH = 0;
            entry->clip->GetWidth(&clipW);
            entry->clip->GetHeight(&clipH);
            if (clipW > kSpliceKitBRAWMaxMetalTextureDim ||
                clipH > kSpliceKitBRAWMaxMetalTextureDim) {
                ctx.scale = blackmagicRawResolutionScaleHalf;
            }
        }
    }
    // BGRAU8 matches kCVPixelFormatType_32BGRA on the destination so the blit
    // is a straight-line copy (no channel swap).
    ctx.format = blackmagicRawResourceFormatBGRAU8;
    ctx.destPixelBuffer = destPixelBuffer;
    ctx.rawSettings = SpliceKitBRAW_CopyRAWSettingsForPath((__bridge CFStringRef)path);
    ctx.remapImmersiveFisheyeToEquirect = (eyeIndex >= 0 && entry->immersiveClip != nullptr);
    if (ctx.remapImmersiveFisheyeToEquirect) {
        ctx.fisheyeHalfFovRadians = SpliceKitBRAWHalfFOVRadiansForImmersiveClip(entry->immersiveClip);
        ctx.fisheyeLensRadiusScale = SpliceKitBRAWLensRadiusScaleForImmersiveClip(entry->immersiveClip);
    }

    if (!SpliceKitBRAWRunDecodeJob(entry, ctx, frameIndex, eyeIndex)) {
        if (ctx.rawSettings) CFRelease(ctx.rawSettings);
        return NO;
    }
    if (!ctx.error.empty()) {
        SpliceKitBRAWTrace([NSString stringWithFormat:@"[host-decode] blit error frame=%u: %s",
                            frameIndex, ctx.error.c_str()]);
        if (ctx.rawSettings) CFRelease(ctx.rawSettings);
        return NO;
    }
    *outWidth = ctx.width;
    *outHeight = ctx.height;
    if (ctx.rawSettings) CFRelease(ctx.rawSettings);
    return YES;
}

// Synchronous decode: open-or-reuse clip, read+decode frame, copy bytes out.
// Returns YES on success. outBytes is malloc'd; caller must free().
// All BRAW SDK work is dispatched to our serial queue so the SDK sees a
// stable thread context, avoiding VT-worker-thread PAC issues.
SPLICEKIT_BRAW_EXTERN_C BOOL SpliceKitBRAW_DecodeFrameBytes(
    CFStringRef pathRef,
    uint32_t frameIndex,
    uint32_t scaleHint,
    uint32_t formatHint,
    uint32_t *outWidth,
    uint32_t *outHeight,
    uint32_t *outSizeBytes,
    void **outBytes)
{
    if (!pathRef || !outWidth || !outHeight || !outSizeBytes || !outBytes) return NO;
    *outWidth = 0;
    *outHeight = 0;
    *outSizeBytes = 0;
    *outBytes = nullptr;

    NSString *path = (__bridge NSString *)pathRef;
    __block BOOL result = NO;
    __block uint32_t w = 0, h = 0, sz = 0;
    __block void *bytes = nullptr;
    dispatch_sync(SpliceKitBRAWWorkQueue(), ^{
        result = SpliceKitBRAWDecodeFrameBytesOnWorkQueue(path, frameIndex, scaleHint, -1, formatHint,
                                                         &w, &h, &sz, &bytes);
    });
    *outWidth = w;
    *outHeight = h;
    *outSizeBytes = sz;
    *outBytes = bytes;
    return result;
}

SPLICEKIT_BRAW_EXTERN_C BOOL SpliceKitBRAW_DecodeFrameBytesEye(
    CFStringRef pathRef,
    uint32_t frameIndex,
    uint32_t scaleHint,
    int eyeIndex,
    uint32_t formatHint,
    uint32_t *outWidth,
    uint32_t *outHeight,
    uint32_t *outSizeBytes,
    void **outBytes)
{
    if (!pathRef || !outWidth || !outHeight || !outSizeBytes || !outBytes) return NO;
    *outWidth = 0;
    *outHeight = 0;
    *outSizeBytes = 0;
    *outBytes = nullptr;

    NSString *path = (__bridge NSString *)pathRef;
    __block BOOL result = NO;
    __block uint32_t w = 0, h = 0, sz = 0;
    __block void *bytes = nullptr;
    dispatch_sync(SpliceKitBRAWWorkQueue(), ^{
        result = SpliceKitBRAWDecodeFrameBytesOnWorkQueue(path, frameIndex, scaleHint, eyeIndex, formatHint,
                                                         &w, &h, &sz, &bytes);
    });
    *outWidth = w;
    *outHeight = h;
    *outSizeBytes = sz;
    *outBytes = bytes;
    return result;
}

// Zero-copy Metal decode: BRAW SDK decodes on GPU and the resulting MTLBuffer
// is GPU-blitted directly into `destPixelBuffer`'s IOSurface-backed texture.
// No CPU-visible copies of the frame. Caller retains ownership of the pixel
// buffer; we fill it and return.
// Per-eye variant: for stereo/immersive clips the VT decoder extracts eye
// index from the incoming FD (via the 'seye' atom on our shim) and passes
// it through here so the BRAW SDK decodes the correct view. eyeIndex < 0
// means monoscopic — falls through to the legacy CreateJobReadFrame path.
SPLICEKIT_BRAW_EXTERN_C BOOL SpliceKitBRAW_DecodeFrameIntoPixelBufferEye(
    CFStringRef pathRef,
    uint32_t frameIndex,
    uint32_t scaleHint,
    int eyeIndex,
    CVPixelBufferRef destPixelBuffer,
    uint32_t *outWidth,
    uint32_t *outHeight)
{
    if (!pathRef || !destPixelBuffer || !outWidth || !outHeight) return NO;
    *outWidth = 0;
    *outHeight = 0;

    // The destination must be BGRA so the blit matches the SDK's BGRAU8 output
    // without a channel-swap shader. IOSurface-backed buffers come from VT's
    // pool which we configured for 32BGRA in StartDecoderSession.
    OSType pixelFormat = CVPixelBufferGetPixelFormatType(destPixelBuffer);
    if (pixelFormat != kCVPixelFormatType_32BGRA) {
        SpliceKitBRAWTrace([NSString stringWithFormat:
            @"[host-decode] destPixelBuffer format 0x%08x != 32BGRA", (unsigned)pixelFormat]);
        return NO;
    }

    NSString *path = (__bridge NSString *)pathRef;
    __block BOOL result = NO;
    __block uint32_t w = 0, h = 0;
    NSTimeInterval t0 = [NSDate timeIntervalSinceReferenceDate];
    dispatch_sync(SpliceKitBRAWWorkQueue(), ^{
        result = SpliceKitBRAWDecodeIntoPixelBufferOnWorkQueue(
            path, frameIndex, scaleHint, eyeIndex, destPixelBuffer, &w, &h);
    });
    NSTimeInterval elapsedMs = ([NSDate timeIntervalSinceReferenceDate] - t0) * 1000.0;

    // Keep the decode hot path quiet by default. Per-frame logging opens the
    // trace file and copies RAW settings, which is measurable at 90 fps.
    BOOL shouldLogDecode = !result || elapsedMs >= 80.0 || SpliceKitBRAWDecodePerfLoggingEnabled();
    if (shouldLogDecode) {
        CFDictionaryRef settings = SpliceKitBRAW_CopyRAWSettingsForPath(pathRef);
        NSNumber *iso = nil;
        if (settings && CFGetTypeID(settings) == CFDictionaryGetTypeID()) {
            iso = ((__bridge NSDictionary *)settings)[@"iso"];
        }
        SpliceKitBRAWTrace([NSString stringWithFormat:
            @"[perf] decode frame=%u eye=%d %.1fms iso=%@ result=%@",
            frameIndex, eyeIndex, elapsedMs, iso ?: @"-", result ? @"ok" : @"fail"]);
        if (settings) CFRelease(settings);
    }
    *outWidth = w;
    *outHeight = h;
    return result;
}

// Legacy entrypoint — still used by older/in-flight VT decoder bundles.
// Forwards to the per-eye variant with eyeIndex=-1 (monoscopic).
SPLICEKIT_BRAW_EXTERN_C BOOL SpliceKitBRAW_DecodeFrameIntoPixelBuffer(
    CFStringRef pathRef,
    uint32_t frameIndex,
    uint32_t scaleHint,
    CVPixelBufferRef destPixelBuffer,
    uint32_t *outWidth,
    uint32_t *outHeight)
{
    return SpliceKitBRAW_DecodeFrameIntoPixelBufferEye(
        pathRef, frameIndex, scaleHint, -1, destPixelBuffer, outWidth, outHeight);
}

SPLICEKIT_BRAW_EXTERN_C void SpliceKitBRAW_ReleaseClip(CFStringRef pathRef) {
    if (!pathRef) return;
    // Serialize release through the same work queue that runs decode jobs so a
    // VT-thread release can't tear down the callback/clip while the work queue
    // is mid-Unbind (std::mutex::lock() in Unbind() throws system_error when
    // the mutex has been freed underneath it — that's the SIGABRT we hit
    // previously on a Metal-pipeline decode).
    NSString *path = (__bridge NSString *)pathRef;
    dispatch_sync(SpliceKitBRAWWorkQueue(), ^{
        SpliceKitBRAWHostReleaseEntry(path);
    });
}

// Query audio track metadata for a clip. Returns YES if the clip has audio and
// all fields were populated. The host's cached BRAW SDK clip is reused (the
// audio clip interface is acquired once per-entry).
SPLICEKIT_BRAW_EXTERN_C BOOL SpliceKitBRAW_GetAudioMetadata(
    CFStringRef pathRef,
    uint32_t *outSampleRate,
    uint32_t *outChannelCount,
    uint32_t *outBitDepth,
    uint64_t *outSampleCount)
{
    if (!pathRef) return NO;
    if (outSampleRate) *outSampleRate = 0;
    if (outChannelCount) *outChannelCount = 0;
    if (outBitDepth) *outBitDepth = 0;
    if (outSampleCount) *outSampleCount = 0;

    NSString *path = (__bridge NSString *)pathRef;
    __block BOOL result = NO;
    __block uint32_t sr = 0, ch = 0, bd = 0;
    __block uint64_t sc = 0;
    dispatch_sync(SpliceKitBRAWWorkQueue(), ^{
        std::string error;
        SpliceKitBRAWHostClipEntry *entry = SpliceKitBRAWHostAcquireEntry(path, error);
        if (!entry || !entry->audioClip) {
            return;
        }
        HRESULT a = entry->audioClip->GetAudioSampleRate(&sr);
        HRESULT b = entry->audioClip->GetAudioChannelCount(&ch);
        HRESULT c = entry->audioClip->GetAudioBitDepth(&bd);
        HRESULT d = entry->audioClip->GetAudioSampleCount(&sc);
        result = (a == S_OK && b == S_OK && c == S_OK && d == S_OK && sr > 0 && ch > 0 && bd > 0 && sc > 0) ? YES : NO;
    });
    if (result) {
        if (outSampleRate) *outSampleRate = sr;
        if (outChannelCount) *outChannelCount = ch;
        if (outBitDepth) *outBitDepth = bd;
        if (outSampleCount) *outSampleCount = sc;
    }
    return result;
}

// Read a range of audio samples via the host's cached BRAW SDK clip. Caller
// provides the destination buffer + capacity. Returns YES on success with the
// actual counts via out params.
SPLICEKIT_BRAW_EXTERN_C BOOL SpliceKitBRAW_ReadAudioSamples(
    CFStringRef pathRef,
    uint64_t startSample,
    uint32_t maxSampleCount,
    void *buffer,
    uint32_t bufferSizeBytes,
    uint32_t *outSamplesRead,
    uint32_t *outBytesRead)
{
    if (!pathRef || !buffer || bufferSizeBytes == 0 || maxSampleCount == 0) return NO;
    if (outSamplesRead) *outSamplesRead = 0;
    if (outBytesRead) *outBytesRead = 0;

    NSString *path = (__bridge NSString *)pathRef;
    __block BOOL result = NO;
    __block uint32_t samplesRead = 0, bytesRead = 0;
    dispatch_sync(SpliceKitBRAWWorkQueue(), ^{
        std::string error;
        SpliceKitBRAWHostClipEntry *entry = SpliceKitBRAWHostAcquireEntry(path, error);
        if (!entry || !entry->audioClip) {
            return;
        }
        HRESULT hr = entry->audioClip->GetAudioSamples((int64_t)startSample,
                                                        buffer,
                                                        bufferSizeBytes,
                                                        maxSampleCount,
                                                        &samplesRead,
                                                        &bytesRead);
        result = (hr == S_OK) ? YES : NO;
    });
    if (outSamplesRead) *outSamplesRead = samplesRead;
    if (outBytesRead) *outBytesRead = bytesRead;
    return result;
}

// Read clip metadata via the host's BRAW SDK state. Lets the decoder bundle
// avoid touching the SDK directly in its StartDecoderSession path. Runs on
// the BRAW work queue so the SDK sees a stable thread context.
SPLICEKIT_BRAW_EXTERN_C BOOL SpliceKitBRAW_ReadClipMetadata(
    CFStringRef pathRef,
    uint32_t *outWidth,
    uint32_t *outHeight,
    float *outFrameRate,
    uint64_t *outFrameCount)
{
    if (!pathRef) return NO;
    if (outWidth) *outWidth = 0;
    if (outHeight) *outHeight = 0;
    if (outFrameRate) *outFrameRate = 0.0f;
    if (outFrameCount) *outFrameCount = 0;

    NSString *path = (__bridge NSString *)pathRef;
    __block BOOL ok = NO;
    __block uint32_t w = 0, h = 0;
    __block float fps = 0.0f;
    __block uint64_t count = 0;
    dispatch_sync(SpliceKitBRAWWorkQueue(), ^{
        std::string error;
        SpliceKitBRAWHostClipEntry *entry = SpliceKitBRAWHostAcquireEntry(path, error);
        if (!entry || !entry->clip) {
            return;
        }
        entry->clip->GetWidth(&w);
        entry->clip->GetHeight(&h);
        entry->clip->GetFrameRate(&fps);
        entry->clip->GetFrameCount(&count);
        ok = (w > 0 && h > 0 && fps > 0 && count > 0);
    });
    if (outWidth) *outWidth = w;
    if (outHeight) *outHeight = h;
    if (outFrameRate) *outFrameRate = fps;
    if (outFrameCount) *outFrameCount = count;
    return ok;
}

#endif
