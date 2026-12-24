//
//  SpliceKitBRAWHostDecoderClipCache.mm
//  Caches SDK clips and serializes clip lifecycle and dimension requests.
//

#import "SpliceKitBRAWInternal.h"

#if SPLICEKIT_HAS_BRAW_SDK

static int kSpliceKitBRAWWorkQueueSpecificKey = 0;

namespace {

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
    NSValue *boxed = SpliceKitBRAWHostClipMap()[path];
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
    if (codec->SetCallback(entry->callback) != S_OK) {
        SpliceKitBRAWHostRetireEntry(entry);
        error = "SetCallback failed";
        return nullptr;
    }
    SpliceKitBRAWHostClipMap()[path] = [NSValue valueWithPointer:entry];

    SpliceKitBRAWTrace([NSString stringWithFormat:@"[host-decode] opened clip %@", path]);
    return entry;
}

void SpliceKitBRAWHostRetireEntry(SpliceKitBRAWHostClipEntry *entry) {
    NSString *path = entry->path;
    if (SpliceKitBRAWHostClipMap()[path].pointerValue == entry) {
        [SpliceKitBRAWHostClipMap() removeObjectForKey:path];
    }
    // A stalled volume can block the SDK drain. The retired codec is never reused.
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        entry->codec->FlushJobs();
        entry->codec->SetCallback(nullptr);
        if (entry->immersiveClip) entry->immersiveClip->Release();
        if (entry->audioClip) entry->audioClip->Release();
        entry->clip->Release();
        if (entry->config) entry->config->Release();
        entry->codec->Release();
        entry->factory->Release();
        delete entry->callback;
        delete entry;
        SpliceKitBRAWTrace([NSString stringWithFormat:@"[host-decode] released clip %@", path]);
    });
}

// Serialize the cache and job submission; VT-thread submission has crashed in SDK dispatch.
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

// Probe SDK dimensions without copying the decoded pixels.
BOOL SpliceKitBRAWProbeScaledDimsForPath(NSString *path,
                                                BlackmagicRawResolutionScale scale,
                                                uint32_t *outW, uint32_t *outH) {
    __block BOOL ok = NO;
    dispatch_block_t work = ^{
        std::string error;
        SpliceKitBRAWHostClipEntry *entry = SpliceKitBRAWHostAcquireEntry(path, error);
        if (!entry) return;
        auto context = std::make_shared<SpliceKitBRAWHostDecodeContext>();
        context->scale = scale;
        context->format = blackmagicRawResourceFormatBGRAU8;
        context->dimensionsOnly = true;
        if (!SpliceKitBRAWRunDecodeJob(entry, context, 0, -1)) return;
        if (outW) *outW = context->width;
        if (outH) *outH = context->height;
        ok = YES;
    };
    if (dispatch_get_specific(&kSpliceKitBRAWWorkQueueSpecificKey)) work();
    else dispatch_sync(SpliceKitBRAWWorkQueue(), work);
    return ok;
}

SPLICEKIT_BRAW_EXTERN_C void SpliceKitBRAW_ReleaseClip(CFStringRef pathRef) {
    if (!pathRef) return;
    NSString *path = (__bridge NSString *)pathRef;
    dispatch_block_t work = ^{
        auto *entry = static_cast<SpliceKitBRAWHostClipEntry *>(SpliceKitBRAWHostClipMap()[path].pointerValue);
        if (entry) SpliceKitBRAWHostRetireEntry(entry);
    };
    if (dispatch_get_specific(&kSpliceKitBRAWWorkQueueSpecificKey)) work();
    else dispatch_async(SpliceKitBRAWWorkQueue(), work);
}

#endif
