//
//  SpliceKitBRAWHostDecoderCallback.mm
//  Runs SDK frame jobs and delivers their CPU and Metal outputs.
//

#import "SpliceKitBRAWInternal.h"

#if SPLICEKIT_HAS_BRAW_SDK

// Order matches braw.probe / the subprocess helper: vtable work on
// frame/processedImage FIRST, then release job. Releasing the job before
// reading the processedImage can tear it down under our feet.
void SpliceKitBRAWHostDecodeCallback::ReadComplete(IBlackmagicRawJob *job, HRESULT result, IBlackmagicRawFrame *frame) {
    auto ctx = Snapshot();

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
            Fail(ctx, "CreateJobDecodeAndProcessFrame failed", hr != S_OK ? hr : E_FAIL);
        }
    } else if (ctx) {
        Fail(ctx, "ReadComplete failed", result != S_OK ? result : E_FAIL);
    }

    if (job) job->Release();
}

void SpliceKitBRAWHostDecodeCallback::ProcessComplete(IBlackmagicRawJob *job, HRESULT result, IBlackmagicRawProcessedImage *processedImage) {
    auto ctx = Snapshot();
    if (!ctx || result != S_OK || !processedImage) {
        if (job) job->Release();
        if (ctx) Fail(ctx, "ProcessComplete returned failure", result != S_OK ? result : E_FAIL);
        return;
    }
    processedImage->AddRef();
    std::lock_guard<std::mutex> lock(ctx->mutex);
    ctx->image = processedImage;
    ctx->imageJob = job;
    ctx->processResult = S_OK;
    ctx->finished = true;
    ctx->cv.notify_all();
}

static bool SpliceKitBRAWConsumeDecodedImage(SpliceKitBRAWHostDecodeContext *ctx) {
    uint32_t w = 0, h = 0;
    ctx->image->GetWidth(&w);
    ctx->image->GetHeight(&h);
    ctx->width = w;
    ctx->height = h;
    if (ctx->dimensionsOnly) return w > 0 && h > 0;

    uint32_t sz = 0;
    void *resource = nullptr;
    BlackmagicRawResourceType resourceType = blackmagicRawResourceTypeBufferCPU;
    ctx->image->GetResourceSizeBytes(&sz);
    ctx->image->GetResourceType(&resourceType);
    ctx->image->GetResource(&resource);

    if (!resource || sz == 0 || sz > 2u * 1024u * 1024u * 1024u || w == 0 || h == 0) {
        ctx->error = "ProcessComplete returned invalid resource";
        return false;
    }

    if (resourceType == blackmagicRawResourceTypeBufferCPU) {
        const auto *bytes = static_cast<const uint8_t *>(resource);
        if (ctx->destPixelBuffer) {
            return ctx->remapImmersiveFisheyeToEquirect
                ? SpliceKitBRAWRemapCPUFisheyeToEquirect(bytes, w, h, ctx->destPixelBuffer,
                    ctx->fisheyeHalfFovRadians, ctx->fisheyeLensRadiusScale, ctx->error)
                : SpliceKitBRAWCopyBGRABytesToPixelBuffer(bytes, w, h, ctx->destPixelBuffer, ctx->error);
        }
    } else if (resourceType == blackmagicRawResourceTypeBufferMetal) {
        id<MTLBuffer> buffer = (__bridge id<MTLBuffer>)resource;
        if (ctx->destPixelBuffer) {
            return ctx->remapImmersiveFisheyeToEquirect
                ? SpliceKitBRAWHostDecodeCallback::EncodeMetalFisheyeToEquirect(buffer, w, h,
                    ctx->destPixelBuffer, ctx->fisheyeHalfFovRadians, ctx->fisheyeLensRadiusScale, ctx->error)
                : SpliceKitBRAWHostDecodeCallback::EncodeMetalBlit(buffer, w, h, ctx->destPixelBuffer, ctx->error);
        }
        resource = buffer.contents;
        if (!resource) {
            ctx->error = "MTLBuffer contents null";
            return false;
        }
    } else {
        ctx->error = "ProcessComplete returned unsupported resource type";
        return false;
    }

    const auto *bytes = static_cast<const uint8_t *>(resource);
    try {
        ctx->bytes.assign(bytes, bytes + sz);
        return true;
    } catch (...) {
        ctx->error = "failed to copy decoded bytes";
        return false;
    }
}

bool SpliceKitBRAWHostDecodeCallback::EncodeMetalBlit(id<MTLBuffer> srcBuffer,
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

bool SpliceKitBRAWHostDecodeCallback::EncodeMetalFisheyeToEquirect(id<MTLBuffer> srcBuffer,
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

bool SpliceKitBRAWRunDecodeJob(SpliceKitBRAWHostClipEntry *entry,
                              const std::shared_ptr<SpliceKitBRAWHostDecodeContext> &context,
                              uint32_t frameIndex,
                              int eyeIndex /* -1 = monoscopic */) {
    auto &ctx = *context;
    ctx.clipProcessingAttributes = SpliceKitBRAWCreateClipProcessingOverride(
        entry->codec, entry->clip, ctx.rawSettings, entry->path);

    IBlackmagicRawJob *readJob = nullptr;
    HRESULT hr;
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
    } else {
        hr = entry->clip->CreateJobReadFrame(frameIndex, &readJob);
    }
    if (hr != S_OK || !readJob) {
        if (readJob) readJob->Release();
        SpliceKitBRAWTrace([NSString stringWithFormat:@"[host-decode] read job creation failed frame=%u eye=%d hr=0x%08X",
                            frameIndex, eyeIndex, (uint32_t)hr]);
        return false;
    }
    entry->callback->Bind(context);
    hr = readJob->Submit();
    if (hr != S_OK) {
        readJob->Release();
        entry->callback->Unbind();
        return false;
    }

    bool finished;
    {
        std::unique_lock<std::mutex> lock(ctx.mutex);
        finished = ctx.cv.wait_for(lock, std::chrono::seconds(10), [&] { return ctx.finished; });
    }
    entry->callback->Unbind();
    if (!finished) {
        SpliceKitBRAWTrace([NSString stringWithFormat:@"[host-decode] timed out frame=%u path=%@", frameIndex, entry->path]);
        SpliceKitBRAWHostRetireEntry(entry);
        return false;
    }

    // The callback never writes into a buffer the caller could reuse after a timeout.
    if (ctx.processResult != S_OK || !SpliceKitBRAWConsumeDecodedImage(&ctx)) {
        SpliceKitBRAWTrace([NSString stringWithFormat:@"[host-decode] decode failed frame=%u error=%s",
                            frameIndex, ctx.error.c_str()]);
        return false;
    }
    return true;
}

#endif
