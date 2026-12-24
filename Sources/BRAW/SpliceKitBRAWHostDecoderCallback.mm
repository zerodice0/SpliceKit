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

void SpliceKitBRAWHostDecodeCallback::ProcessComplete(IBlackmagicRawJob *job, HRESULT result, IBlackmagicRawProcessedImage *processedImage) {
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

#endif
