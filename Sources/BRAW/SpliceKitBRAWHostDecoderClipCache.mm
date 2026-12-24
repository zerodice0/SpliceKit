//
//  SpliceKitBRAWHostDecoderClipCache.mm
//  Caches SDK clips and serializes clip lifecycle and dimension requests.
//

#import "SpliceKitBRAWInternal.h"

#if SPLICEKIT_HAS_BRAW_SDK

static int kSpliceKitBRAWWorkQueueSpecificKey = 0;
static void SpliceKitBRAWHostInvalidateEntry(NSString *path);

namespace {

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

} // namespace

SpliceKitBRAWHostClipEntry *SpliceKitBRAWHostAcquireEntry(NSString *path, std::string &error) {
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

namespace {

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
dispatch_queue_t SpliceKitBRAWWorkQueue(void) {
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

BlackmagicRawResolutionScale SpliceKitBRAWScaleForHint(uint32_t scaleHint) {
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

#endif
