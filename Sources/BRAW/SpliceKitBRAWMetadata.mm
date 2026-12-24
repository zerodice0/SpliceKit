//
//  SpliceKitBRAWMetadata.mm
//  Loads the Blackmagic RAW SDK and reads clip metadata, immersive video information, and motion samples.
//

#import "SpliceKitBRAWInternal.h"

#if SPLICEKIT_HAS_BRAW_SDK

typedef IBlackmagicRawFactory *(*SpliceKitBRAWCreateFactoryFn)(void);
typedef IBlackmagicRawFactory *(*SpliceKitBRAWCreateFactoryFromPathFn)(CFStringRef loadPath);

NSString *SpliceKitBRAWHRESULTString(HRESULT value) {
    return [NSString stringWithFormat:@"0x%08X", (unsigned int)value];
}

static NSString *SpliceKitBRAWCopyNSString(CFStringRef value) {
    if (!value) return nil;
    return [(__bridge NSString *)value copy];
}

static NSString *SpliceKitBRAWResourceFormatName(BlackmagicRawResourceFormat format) {
    switch (format) {
        case blackmagicRawResourceFormatRGBAU8: return @"RGBAU8";
        case blackmagicRawResourceFormatBGRAU8: return @"BGRAU8";
        case blackmagicRawResourceFormatRGBU16: return @"RGBU16";
        case blackmagicRawResourceFormatRGBAU16: return @"RGBAU16";
        case blackmagicRawResourceFormatBGRAU16: return @"BGRAU16";
        case blackmagicRawResourceFormatRGBU16Planar: return @"RGBU16Planar";
        case blackmagicRawResourceFormatRGBF32: return @"RGBF32";
        case blackmagicRawResourceFormatRGBAF32: return @"RGBAF32";
        case blackmagicRawResourceFormatBGRAF32: return @"BGRAF32";
        case blackmagicRawResourceFormatRGBF32Planar: return @"RGBF32Planar";
        case blackmagicRawResourceFormatRGBF16: return @"RGBF16";
        case blackmagicRawResourceFormatRGBAF16: return @"RGBAF16";
        case blackmagicRawResourceFormatBGRAF16: return @"BGRAF16";
        case blackmagicRawResourceFormatRGBF16Planar: return @"RGBF16Planar";
        default: return [NSString stringWithFormat:@"0x%08X", format];
    }
}

static NSString *SpliceKitBRAWResourceTypeName(BlackmagicRawResourceType type) {
    switch (type) {
        case blackmagicRawResourceTypeBufferCPU: return @"BufferCPU";
        case blackmagicRawResourceTypeBufferMetal: return @"BufferMetal";
        case blackmagicRawResourceTypeBufferCUDA: return @"BufferCUDA";
        case blackmagicRawResourceTypeBufferOpenCL: return @"BufferOpenCL";
        default: return [NSString stringWithFormat:@"0x%08X", type];
    }
}

static NSString *SpliceKitBRAWVariantTypeName(BlackmagicRawVariantType type) {
    switch (type) {
        case blackmagicRawVariantTypeEmpty: return @"empty";
        case blackmagicRawVariantTypeU8: return @"u8";
        case blackmagicRawVariantTypeS16: return @"s16";
        case blackmagicRawVariantTypeU16: return @"u16";
        case blackmagicRawVariantTypeS32: return @"s32";
        case blackmagicRawVariantTypeU32: return @"u32";
        case blackmagicRawVariantTypeFloat32: return @"float32";
        case blackmagicRawVariantTypeString: return @"string";
        case blackmagicRawVariantTypeSafeArray: return @"safeArray";
        case blackmagicRawVariantTypeFloat64: return @"float64";
        default: return [NSString stringWithFormat:@"0x%08X", type];
    }
}

id SpliceKitBRAWVariantPreview(const Variant *value, NSUInteger maxArrayItems) {
    switch (value->vt) {
        case blackmagicRawVariantTypeS16:
            return @(value->iVal);
        case blackmagicRawVariantTypeU16:
            return @(value->uiVal);
        case blackmagicRawVariantTypeS32:
            return @(value->intVal);
        case blackmagicRawVariantTypeU32:
            return @(value->uintVal);
        case blackmagicRawVariantTypeFloat32:
            return @(value->fltVal);
        case blackmagicRawVariantTypeFloat64:
            return @(value->dblVal);
        case blackmagicRawVariantTypeString:
            return value->bstrVal ? [(__bridge NSString *)value->bstrVal copy] : (id)[NSNull null];
        case blackmagicRawVariantTypeSafeArray: {
            if (!value->parray) return @[];

            void *data = nullptr;
            if (FAILED(SafeArrayAccessData(value->parray, &data)) || !data) return @[];

            BlackmagicRawVariantType elementType = blackmagicRawVariantTypeEmpty;
            if (FAILED(SafeArrayGetVartype(value->parray, &elementType))) return @[];

            long lBound = 0;
            long uBound = -1;
            if (FAILED(SafeArrayGetLBound(value->parray, 1, &lBound)) ||
                FAILED(SafeArrayGetUBound(value->parray, 1, &uBound)) ||
                uBound < lBound) {
                return @[];
            }

            NSUInteger total = (NSUInteger)((uBound - lBound) + 1);
            NSUInteger count = MIN(total, maxArrayItems);
            NSMutableArray *preview = [NSMutableArray arrayWithCapacity:count];

            for (NSUInteger i = 0; i < count; i++) {
                switch (elementType) {
                    case blackmagicRawVariantTypeU8:
                        [preview addObject:@(((uint8_t *)data)[i])];
                        break;
                    case blackmagicRawVariantTypeS16:
                        [preview addObject:@(((int16_t *)data)[i])];
                        break;
                    case blackmagicRawVariantTypeU16:
                        [preview addObject:@(((uint16_t *)data)[i])];
                        break;
                    case blackmagicRawVariantTypeS32:
                        [preview addObject:@(((int32_t *)data)[i])];
                        break;
                    case blackmagicRawVariantTypeU32:
                        [preview addObject:@(((uint32_t *)data)[i])];
                        break;
                    case blackmagicRawVariantTypeFloat32:
                        [preview addObject:@(((float *)data)[i])];
                        break;
                    case blackmagicRawVariantTypeFloat64:
                        [preview addObject:@(((double *)data)[i])];
                        break;
                    default:
                        [preview addObject:SpliceKitBRAWVariantTypeName(elementType)];
                        break;
                }
            }

            return @{
                @"elementType": SpliceKitBRAWVariantTypeName(elementType),
                @"count": @(total),
                @"preview": preview,
            };
        }
        case blackmagicRawVariantTypeEmpty:
            return [NSNull null];
        default:
            return [NSString stringWithFormat:@"Unsupported variant type %@", SpliceKitBRAWVariantTypeName(value->vt)];
    }
}

static NSDictionary *SpliceKitBRAWMetadataEntry(CFStringRef key, const Variant *value, NSUInteger maxArrayItems) {
    NSString *keyString = key ? [(__bridge NSString *)key copy] : @"<unknown>";
    return @{
        @"key": keyString,
        @"type": SpliceKitBRAWVariantTypeName(value->vt),
        @"value": SpliceKitBRAWVariantPreview(value, maxArrayItems) ?: (id)[NSNull null],
    };
}

static NSArray<NSDictionary *> *SpliceKitBRAWMetadataSample(IBlackmagicRawMetadataIterator *iterator,
                                                            NSUInteger limit) {
    if (!iterator || limit == 0) return @[];

    NSMutableArray<NSDictionary *> *entries = [NSMutableArray array];
    for (NSUInteger index = 0; index < limit; index++) {
        CFStringRef key = nullptr;
        HRESULT keyResult = iterator->GetKey(&key);
        if (keyResult != S_OK || !key) break;

        Variant value;
        if (FAILED(VariantInit(&value))) break;

        HRESULT dataResult = iterator->GetData(&value);
        if (dataResult == S_OK) {
            [entries addObject:SpliceKitBRAWMetadataEntry(key, &value, 12)];
        }
        VariantClear(&value);

        HRESULT nextResult = iterator->Next();
        if (nextResult != S_OK) break;
    }

    return entries;
}

struct SpliceKitBRAWDecodeContext {
    HRESULT readResult = E_FAIL;
    HRESULT processResult = E_FAIL;
    bool sawRead = false;
    bool sawProcess = false;
    uint32_t width = 0;
    uint32_t height = 0;
    uint32_t resourceSizeBytes = 0;
    BlackmagicRawResourceType resourceType = blackmagicRawResourceTypeBufferCPU;
    BlackmagicRawResourceFormat resourceFormat = blackmagicRawResourceFormatRGBAU8;
    std::string error;
};

class SpliceKitBRAWDecodeCallback : public IBlackmagicRawCallback {
public:
    explicit SpliceKitBRAWDecodeCallback(SpliceKitBRAWDecodeContext *context)
    : _context(context) {}

    void ReadComplete(IBlackmagicRawJob *job, HRESULT result, IBlackmagicRawFrame *frame) override {
        _context->sawRead = true;
        _context->readResult = result;

        if (result == S_OK && frame) {
            frame->SetResolutionScale(blackmagicRawResolutionScaleHalf);
            frame->SetResourceFormat(blackmagicRawResourceFormatRGBAU8);

            IBlackmagicRawJob *decodeJob = nullptr;
            HRESULT decodeResult = frame->CreateJobDecodeAndProcessFrame(nullptr, nullptr, &decodeJob);
            if (decodeResult == S_OK && decodeJob) {
                HRESULT submitResult = decodeJob->Submit();
                if (submitResult != S_OK) {
                    _context->processResult = submitResult;
                    _context->error = "CreateJobDecodeAndProcessFrame submit failed";
                    decodeJob->Release();
                }
            } else {
                _context->processResult = decodeResult;
                _context->error = "CreateJobDecodeAndProcessFrame failed";
            }
        } else if (result != S_OK) {
            _context->error = "CreateJobReadFrame failed";
        }

        if (job) job->Release();
    }

    void DecodeComplete(IBlackmagicRawJob *, HRESULT) override {}

    void ProcessComplete(IBlackmagicRawJob *job, HRESULT result, IBlackmagicRawProcessedImage *processedImage) override {
        _context->sawProcess = true;
        _context->processResult = result;

        if (result == S_OK && processedImage) {
            processedImage->GetWidth(&_context->width);
            processedImage->GetHeight(&_context->height);
            processedImage->GetResourceType(&_context->resourceType);
            processedImage->GetResourceFormat(&_context->resourceFormat);
            processedImage->GetResourceSizeBytes(&_context->resourceSizeBytes);
        } else if (_context->error.empty()) {
            _context->error = "ProcessComplete returned failure";
        }

        if (job) job->Release();
    }

    void TrimProgress(IBlackmagicRawJob *, float) override {}
    void TrimComplete(IBlackmagicRawJob *, HRESULT) override {}
    void SidecarMetadataParseWarning(IBlackmagicRawClip *, CFStringRef, uint32_t, CFStringRef) override {}
    void SidecarMetadataParseError(IBlackmagicRawClip *, CFStringRef, uint32_t, CFStringRef) override {}
    void PreparePipelineComplete(void *, HRESULT) override {}

    HRESULT STDMETHODCALLTYPE QueryInterface(REFIID, LPVOID *) override {
        return E_NOINTERFACE;
    }

    ULONG STDMETHODCALLTYPE AddRef(void) override { return 1; }
    ULONG STDMETHODCALLTYPE Release(void) override { return 1; }

private:
    SpliceKitBRAWDecodeContext *_context;
};

static NSArray<NSDictionary *> *SpliceKitBRAWFrameworkCandidates(void) {
    return @[
        @{
            @"binary": @"/Applications/Blackmagic RAW/Blackmagic RAW SDK/Mac/Libraries/BlackmagicRawAPI.framework/BlackmagicRawAPI",
            @"loadPath": @"/Applications/Blackmagic RAW/Blackmagic RAW SDK/Mac/Libraries",
        },
        @{
            @"binary": @"/Applications/Blackmagic RAW/Blackmagic RAW Player.app/Contents/Frameworks/BlackmagicRawAPI.framework/BlackmagicRawAPI",
            @"loadPath": @"/Applications/Blackmagic RAW/Blackmagic RAW Player.app/Contents/Frameworks",
        },
    ];
}

IBlackmagicRawFactory *SpliceKitBRAWCreateFactory(NSString **frameworkBinaryOut,
                                                         NSString **frameworkLoadPathOut,
                                                         NSString **errorOut) {
    NSMutableArray<NSString *> *attempts = [NSMutableArray array];

    for (NSDictionary *candidate in SpliceKitBRAWFrameworkCandidates()) {
        NSString *binary = candidate[@"binary"];
        NSString *loadPath = candidate[@"loadPath"];

        if (![[NSFileManager defaultManager] fileExistsAtPath:binary]) {
            [attempts addObject:[NSString stringWithFormat:@"%@ (missing)", binary]];
            continue;
        }

        void *image = dlopen(binary.UTF8String, RTLD_NOW | RTLD_GLOBAL);
        if (!image) {
            const char *message = dlerror();
            [attempts addObject:[NSString stringWithFormat:@"%@ (dlopen failed: %s)",
                                 binary, message ?: "unknown"]];
            continue;
        }

        auto fromPath = (SpliceKitBRAWCreateFactoryFromPathFn)dlsym(image, "CreateBlackmagicRawFactoryInstanceFromPath");
        auto direct = (SpliceKitBRAWCreateFactoryFn)dlsym(image, "CreateBlackmagicRawFactoryInstance");

        IBlackmagicRawFactory *factory = nullptr;
        if (fromPath) {
            factory = fromPath((__bridge CFStringRef)loadPath);
        }
        if (!factory && direct) {
            factory = direct();
        }
        if (!factory) {
            [attempts addObject:[NSString stringWithFormat:@"%@ (factory creation returned null)", binary]];
            continue;
        }

        if (frameworkBinaryOut) *frameworkBinaryOut = binary;
        if (frameworkLoadPathOut) *frameworkLoadPathOut = loadPath;
        return factory;
    }

    if (errorOut) {
        *errorOut = attempts.count > 0
            ? [NSString stringWithFormat:@"Unable to load Blackmagic RAW SDK: %@",
               [attempts componentsJoinedByString:@"; "]]
            : @"Unable to load Blackmagic RAW SDK";
    }
    return nullptr;
}

static NSString *SpliceKitBRAWResolutionScaleName(BlackmagicRawResolutionScale scale) {
    switch (scale) {
        case blackmagicRawResolutionScaleFull: return @"full";
        case blackmagicRawResolutionScaleHalf: return @"half";
        case blackmagicRawResolutionScaleQuarter: return @"quarter";
        case blackmagicRawResolutionScaleEighth: return @"eighth";
        default: return [NSString stringWithFormat:@"0x%08X", (unsigned int)scale];
    }
}

static NSArray<NSDictionary *> *SpliceKitBRAWFallbackResolutions(uint32_t width, uint32_t height) {
    if (width == 0 || height == 0) return @[];

    const struct {
        NSString *__unsafe_unretained name;
        uint32_t divisor;
    } specs[] = {
        { @"full", 1 },
        { @"half", 2 },
        { @"quarter", 4 },
        { @"eighth", 8 },
    };

    NSMutableArray<NSDictionary *> *items = [NSMutableArray arrayWithCapacity:4];
    for (size_t i = 0; i < sizeof(specs) / sizeof(specs[0]); i++) {
        [items addObject:@{
            @"scale": specs[i].name,
            @"width": @(MAX((uint32_t)1, width / specs[i].divisor)),
            @"height": @(MAX((uint32_t)1, height / specs[i].divisor)),
        }];
    }
    return items;
}

static NSArray<NSDictionary *> *SpliceKitBRAWResolutionsForClip(IBlackmagicRawClip *clip,
                                                                uint32_t width,
                                                                uint32_t height) {
    NSMutableArray<NSDictionary *> *items = [NSMutableArray array];
    IBlackmagicRawClipResolutions *resolutions = nullptr;
    if (clip &&
        clip->QueryInterface(IID_IBlackmagicRawClipResolutions, (LPVOID *)&resolutions) == S_OK &&
        resolutions) {
        BlackmagicRawResolutionScale scales[] = {
            blackmagicRawResolutionScaleFull,
            blackmagicRawResolutionScaleHalf,
            blackmagicRawResolutionScaleQuarter,
            blackmagicRawResolutionScaleEighth,
        };
        for (BlackmagicRawResolutionScale scale : scales) {
            uint32_t scaledWidth = 0;
            uint32_t scaledHeight = 0;
            if (resolutions->GetClosestResolutionForScale(scale, &scaledWidth, &scaledHeight) == S_OK &&
                scaledWidth > 0 &&
                scaledHeight > 0) {
                [items addObject:@{
                    @"scale": SpliceKitBRAWResolutionScaleName(scale),
                    @"width": @(scaledWidth),
                    @"height": @(scaledHeight),
                }];
            }
        }

        if (items.count == 0) {
            uint32_t count = 0;
            if (resolutions->GetResolutionCount(&count) == S_OK) {
                for (uint32_t i = 0; i < MIN(count, (uint32_t)16); i++) {
                    uint32_t resolvedWidth = 0;
                    uint32_t resolvedHeight = 0;
                    uint32_t recordedWidth = 0;
                    uint32_t recordedHeight = 0;
                    if (resolutions->GetResolution(i, &resolvedWidth, &resolvedHeight) != S_OK ||
                        resolvedWidth == 0 ||
                        resolvedHeight == 0) {
                        continue;
                    }
                    NSMutableDictionary *entry = [@{
                        @"index": @(i),
                        @"width": @(resolvedWidth),
                        @"height": @(resolvedHeight),
                    } mutableCopy];
                    if (resolutions->GetRecordedResolution(i, &recordedWidth, &recordedHeight) == S_OK &&
                        recordedWidth > 0 &&
                        recordedHeight > 0) {
                        entry[@"recordedWidth"] = @(recordedWidth);
                        entry[@"recordedHeight"] = @(recordedHeight);
                    }
                    [items addObject:entry];
                }
            }
        }

        resolutions->Release();
    }

    if (items.count == 0) {
        [items addObjectsFromArray:SpliceKitBRAWFallbackResolutions(width, height)];
    }
    return items;
}

static void SpliceKitBRAWAddImmersiveInfo(IBlackmagicRawClip *clip,
                                          NSMutableDictionary *result,
                                          uint32_t width,
                                          uint32_t height,
                                          BOOL forceFallback) {
    if (!clip || !result) return;

    IBlackmagicRawClipImmersiveVideo *immersive = nullptr;
    BOOL hasImmersive = (clip->QueryInterface(IID_IBlackmagicRawClipImmersiveVideo,
                                              (LPVOID *)&immersive) == S_OK &&
                         immersive);
    if (!hasImmersive && !forceFallback) return;

    NSMutableDictionary *info = [@{
        @"available": @(hasImmersive),
        @"heroEye": @"right",
        @"heroEyeIndex": @1,
        @"resolutions": SpliceKitBRAWResolutionsForClip(clip, width, height),
    } mutableCopy];

    if (hasImmersive) {
        uint32_t distanceBetweenLenses = 0;
        int32_t comfortDisparityAdjustment = 0;
        uint32_t horizontalFieldOfView = 0;
        if (immersive->GetDistanceBetweenLenses(&distanceBetweenLenses) == S_OK) {
            info[@"distanceBetweenLenses"] = @(distanceBetweenLenses);
        }
        if (immersive->GetComfortDisparityAdjustment(&comfortDisparityAdjustment) == S_OK) {
            info[@"comfortDisparityAdjustment"] = @(comfortDisparityAdjustment);
        }
        if (immersive->GetHorizontalFieldOfView(&horizontalFieldOfView) == S_OK) {
            info[@"horizontalFieldOfView"] = @(horizontalFieldOfView);
        }

        NSMutableDictionary *attributes = [NSMutableDictionary dictionary];
        const struct {
            BlackmagicRawImmersiveAttribute attribute;
            NSString *__unsafe_unretained key;
        } attributeSpecs[] = {
            { blackmagicRawImmersiveAttributeOpticalLensProcessingDataFileUUID, @"opticalLensProcessingDataFileUUID" },
            { blackmagicRawImmersiveAttributeOpticalILPDFileName, @"opticalILPDFileName" },
            { blackmagicRawImmersiveAttributeOpticalInteraxial, @"opticalInteraxial" },
            { blackmagicRawImmersiveAttributeOpticalProjectionKind, @"opticalProjectionKind" },
            { blackmagicRawImmersiveAttributeOpticalCalibrationType, @"opticalCalibrationType" },
            { blackmagicRawImmersiveAttributeOpticalProjectionData, @"opticalProjectionData" },
        };
        for (size_t i = 0; i < sizeof(attributeSpecs) / sizeof(attributeSpecs[0]); i++) {
            Variant value;
            if (VariantInit(&value) != S_OK) continue;
            if (immersive->GetImmersiveAttribute(attributeSpecs[i].attribute, &value) == S_OK) {
                attributes[attributeSpecs[i].key] = SpliceKitBRAWVariantPreview(&value, 8) ?: (id)[NSNull null];
            }
            VariantClear(&value);
        }
        if (attributes.count > 0) info[@"attributes"] = attributes;

        immersive->Release();
    }

    result[@"immersive"] = info;
}

NSDictionary *SpliceKitBRAWProbeClip(IBlackmagicRawFactory *factory,
                                            NSString *path,
                                            NSInteger decodeFrameIndex,
                                            NSUInteger metadataLimit,
                                            BOOL includeMetadata,
                                            BOOL includeProcessing,
                                            BOOL includeAudio) {
    NSMutableDictionary *result = [@{
        @"path": path ?: @"",
    } mutableCopy];

    if (path.length == 0) {
        result[@"error"] = @"Missing clip path";
        return result;
    }

    if (![[NSFileManager defaultManager] fileExistsAtPath:path]) {
        result[@"error"] = @"Clip path does not exist";
        return result;
    }

    IBlackmagicRaw *codec = nullptr;
    IBlackmagicRawClip *clip = nullptr;
    IBlackmagicRawConfiguration *configuration = nullptr;

    HRESULT status = factory->CreateCodec(&codec);
    if (status != S_OK || !codec) {
        result[@"error"] = [NSString stringWithFormat:@"CreateCodec failed (%@)", SpliceKitBRAWHRESULTString(status)];
        return result;
    }

    status = codec->QueryInterface(IID_IBlackmagicRawConfiguration, (LPVOID *)&configuration);
    if (status == S_OK && configuration) {
        configuration->SetPipeline(blackmagicRawPipelineCPU, nullptr, nullptr);

        CFStringRef sdkVersionRef = nullptr;
        if (configuration->GetVersion(&sdkVersionRef) == S_OK && sdkVersionRef) {
            result[@"sdkVersion"] = SpliceKitBRAWCopyNSString(sdkVersionRef);
        }

        CFStringRef supportVersionRef = nullptr;
        if (configuration->GetCameraSupportVersion(&supportVersionRef) == S_OK && supportVersionRef) {
            result[@"cameraSupportVersion"] = SpliceKitBRAWCopyNSString(supportVersionRef);
        }

        uint32_t cpuThreads = 0;
        if (configuration->GetCPUThreads(&cpuThreads) == S_OK) {
            result[@"cpuThreads"] = @(cpuThreads);
        }
    }

    status = codec->OpenClip((__bridge CFStringRef)path, &clip);
    if (status != S_OK || !clip) {
        result[@"error"] = [NSString stringWithFormat:@"OpenClip failed (%@)", SpliceKitBRAWHRESULTString(status)];
        if (configuration) configuration->Release();
        codec->Release();
        return result;
    }

    uint32_t width = 0;
    uint32_t height = 0;
    float frameRate = 0.0f;
    uint64_t frameCount = 0;
    bool sidecarAttached = false;
    uint32_t multicardFileCount = 0;

    if (clip->GetWidth(&width) == S_OK) result[@"width"] = @(width);
    if (clip->GetHeight(&height) == S_OK) result[@"height"] = @(height);
    if (clip->GetFrameRate(&frameRate) == S_OK) result[@"frameRate"] = @(frameRate);
    if (clip->GetFrameCount(&frameCount) == S_OK) result[@"frameCount"] = @(frameCount);
    if (clip->GetSidecarFileAttached(&sidecarAttached) == S_OK) result[@"sidecarAttached"] = @(sidecarAttached);
    if (clip->GetMulticardFileCount(&multicardFileCount) == S_OK) result[@"multicardFileCount"] = @(multicardFileCount);

    SpliceKitBRAWAddImmersiveInfo(clip, result, width, height, NO);

    if (includeMetadata) {
        CFStringRef timecodeRef = nullptr;
        if (frameCount > 0 && clip->GetTimecodeForFrame(0, &timecodeRef) == S_OK && timecodeRef) {
            result[@"startTimecode"] = SpliceKitBRAWCopyNSString(timecodeRef);
        }

        CFStringRef cameraTypeRef = nullptr;
        if (clip->GetCameraType(&cameraTypeRef) == S_OK && cameraTypeRef) {
            result[@"cameraType"] = SpliceKitBRAWCopyNSString(cameraTypeRef);
        }

        IBlackmagicRawMetadataIterator *metadataIterator = nullptr;
        if (clip->GetMetadataIterator(&metadataIterator) == S_OK && metadataIterator) {
            result[@"metadataSample"] = SpliceKitBRAWMetadataSample(metadataIterator, metadataLimit);
            metadataIterator->Release();
        }
    }

    IBlackmagicRawClipProcessingAttributes *clipAttributes = nullptr;
    if (includeProcessing &&
        clip->CloneClipProcessingAttributes(&clipAttributes) == S_OK &&
        clipAttributes) {
        NSMutableDictionary *processing = [NSMutableDictionary dictionary];

        struct ClipAttributeSpec {
            BlackmagicRawClipProcessingAttribute attribute;
            NSString *key;
        };

        const ClipAttributeSpec attributeSpecs[] = {
            { blackmagicRawClipProcessingAttributeGamma, @"gamma" },
            { blackmagicRawClipProcessingAttributeGamut, @"gamut" },
            { blackmagicRawClipProcessingAttributeColorScienceGen, @"colorScienceGen" },
            { blackmagicRawClipProcessingAttributeHighlightRecovery, @"highlightRecovery" },
        };

        for (const ClipAttributeSpec &spec : attributeSpecs) {
            Variant value;
            if (VariantInit(&value) != S_OK) continue;
            if (clipAttributes->GetClipAttribute(spec.attribute, &value) == S_OK) {
                processing[spec.key] = SpliceKitBRAWVariantPreview(&value, 8) ?: (id)[NSNull null];
            }
            VariantClear(&value);
        }

        uint32_t isoValues[32] = {0};
        uint32_t isoCount = 32;
        bool isoReadOnly = false;
        if (clipAttributes->GetISOList(isoValues, &isoCount, &isoReadOnly) == S_OK && isoCount > 0) {
            NSMutableArray *isoList = [NSMutableArray arrayWithCapacity:isoCount];
            for (uint32_t i = 0; i < isoCount; i++) {
                [isoList addObject:@(isoValues[i])];
            }
            processing[@"isoList"] = isoList;
            processing[@"isoListReadOnly"] = @(isoReadOnly);
        }

        IBlackmagicRawPost3DLUT *lut = nullptr;
        if (clipAttributes->GetPost3DLUT(&lut) == S_OK && lut) {
            NSMutableDictionary *lutInfo = [NSMutableDictionary dictionary];
            CFStringRef nameRef = nullptr;
            CFStringRef titleRef = nullptr;
            uint32_t lutSize = 0;
            if (lut->GetName(&nameRef) == S_OK && nameRef) lutInfo[@"name"] = SpliceKitBRAWCopyNSString(nameRef);
            if (lut->GetTitle(&titleRef) == S_OK && titleRef) lutInfo[@"title"] = SpliceKitBRAWCopyNSString(titleRef);
            if (lut->GetSize(&lutSize) == S_OK) lutInfo[@"size"] = @(lutSize);
            if (lutInfo.count > 0) processing[@"post3DLUT"] = lutInfo;
            lut->Release();
        }

        if (processing.count > 0) result[@"processing"] = processing;
        clipAttributes->Release();
    }

    IBlackmagicRawClipAudio *audio = nullptr;
    if (includeAudio &&
        clip->QueryInterface(IID_IBlackmagicRawClipAudio, (LPVOID *)&audio) == S_OK &&
        audio) {
        NSMutableDictionary *audioInfo = [NSMutableDictionary dictionary];
        BlackmagicRawAudioFormat audioFormat = blackmagicRawAudioFormatPCMLittleEndian;
        uint32_t bitDepth = 0;
        uint32_t channelCount = 0;
        uint32_t sampleRate = 0;
        uint64_t sampleCount = 0;

        if (audio->GetAudioFormat(&audioFormat) == S_OK) {
            audioInfo[@"format"] = [NSString stringWithFormat:@"0x%08X", audioFormat];
        }
        if (audio->GetAudioBitDepth(&bitDepth) == S_OK) audioInfo[@"bitDepth"] = @(bitDepth);
        if (audio->GetAudioChannelCount(&channelCount) == S_OK) audioInfo[@"channelCount"] = @(channelCount);
        if (audio->GetAudioSampleRate(&sampleRate) == S_OK) audioInfo[@"sampleRate"] = @(sampleRate);
        if (audio->GetAudioSampleCount(&sampleCount) == S_OK) audioInfo[@"sampleCount"] = @(sampleCount);

        if (audioInfo.count > 0) result[@"audio"] = audioInfo;
        audio->Release();
    }

    if (decodeFrameIndex >= 0 && frameCount > 0) {
        NSInteger clampedIndex = MIN((NSInteger)frameCount - 1, MAX((NSInteger)0, decodeFrameIndex));
        SpliceKitBRAWDecodeContext decodeContext;
        SpliceKitBRAWDecodeCallback callback(&decodeContext);

        status = codec->SetCallback(&callback);
        if (status != S_OK) {
            result[@"decode"] = @{
                @"frameIndex": @(clampedIndex),
                @"error": [NSString stringWithFormat:@"SetCallback failed (%@)", SpliceKitBRAWHRESULTString(status)],
            };
        } else {
            IBlackmagicRawJob *readJob = nullptr;
            status = clip->CreateJobReadFrame((uint64_t)clampedIndex, &readJob);
            if (status == S_OK && readJob) {
                status = readJob->Submit();
                if (status != S_OK) {
                    readJob->Release();
                } else {
                    codec->FlushJobs();
                }
            }

            NSMutableDictionary *decode = [@{
                @"frameIndex": @(clampedIndex),
            } mutableCopy];

            if (status != S_OK) {
                decode[@"error"] = [NSString stringWithFormat:@"CreateJobReadFrame/Submit failed (%@)",
                                     SpliceKitBRAWHRESULTString(status)];
            } else {
                decode[@"readResult"] = SpliceKitBRAWHRESULTString(decodeContext.readResult);
                decode[@"processResult"] = SpliceKitBRAWHRESULTString(decodeContext.processResult);
                decode[@"sawRead"] = @(decodeContext.sawRead);
                decode[@"sawProcess"] = @(decodeContext.sawProcess);
                if (decodeContext.sawProcess && decodeContext.processResult == S_OK) {
                    decode[@"width"] = @(decodeContext.width);
                    decode[@"height"] = @(decodeContext.height);
                    decode[@"resourceFormat"] = SpliceKitBRAWResourceFormatName(decodeContext.resourceFormat);
                    decode[@"resourceType"] = SpliceKitBRAWResourceTypeName(decodeContext.resourceType);
                    decode[@"resourceSizeBytes"] = @(decodeContext.resourceSizeBytes);
                    decode[@"resolutionScale"] = @"half";
                }
                if (!decodeContext.error.empty()) {
                    decode[@"error"] = [NSString stringWithUTF8String:decodeContext.error.c_str()];
                }
            }

            result[@"decode"] = decode;
        }
    }

    clip->Release();
    if (configuration) configuration->Release();
    codec->Release();
    return result;
}

SPLICEKIT_BRAW_EXTERN_C NSDictionary *SpliceKit_handleBRAWDescribeImmersive(NSDictionary *params) {
    NSMutableDictionary *probeParams = [params isKindOfClass:[NSDictionary class]]
        ? [params mutableCopy]
        : [NSMutableDictionary dictionary];
    probeParams[@"includeMetadata"] = @YES;
    probeParams[@"includeProcessing"] = @YES;
    probeParams[@"includeAudio"] = @NO;

    NSDictionary *probe = SpliceKit_handleBRAWProbe(probeParams);
    if (probe[@"error"]) return probe;

    NSMutableDictionary *result = [probe mutableCopy];
    NSArray *clips = [probe[@"clips"] isKindOfClass:[NSArray class]] ? probe[@"clips"] : @[];
    NSMutableArray *decoratedClips = [NSMutableArray arrayWithCapacity:clips.count];
    for (id item in clips) {
        if (![item isKindOfClass:[NSDictionary class]]) continue;
        NSMutableDictionary *clip = [(NSDictionary *)item mutableCopy];
        if (![clip[@"immersive"] isKindOfClass:[NSDictionary class]]) {
            uint32_t width = [clip[@"width"] respondsToSelector:@selector(unsignedIntValue)]
                ? [clip[@"width"] unsignedIntValue]
                : 0;
            uint32_t height = [clip[@"height"] respondsToSelector:@selector(unsignedIntValue)]
                ? [clip[@"height"] unsignedIntValue]
                : 0;
            if (width > 0 && height > 0) {
                clip[@"immersive"] = @{
                    @"available": @NO,
                    @"heroEye": @"right",
                    @"heroEyeIndex": @1,
                    @"resolutions": SpliceKitBRAWFallbackResolutions(width, height),
                    @"source": @"fallback",
                };
            }
        }
        [decoratedClips addObject:clip];
    }
    result[@"clips"] = decoratedClips;
    result[@"status"] = probe[@"status"] ?: @"ok";
    return result;
}

template <typename MotionT>
static NSDictionary *SpliceKitBRAWMotionDictionary(MotionT *motion,
                                                   uint64_t startIndex,
                                                   uint32_t requestedCount) {
    if (!motion) return @{@"available": @NO};

    float sampleRate = 0.0f;
    uint32_t totalCount = 0;
    uint32_t sampleSize = 0;
    HRESULT rateStatus = motion->GetSampleRate(&sampleRate);
    HRESULT countStatus = motion->GetSampleCount(&totalCount);
    HRESULT sizeStatus = motion->GetSampleSize(&sampleSize);
    if (rateStatus != S_OK || countStatus != S_OK || sizeStatus != S_OK || sampleSize == 0) {
        return @{
            @"available": @NO,
            @"sampleRateStatus": SpliceKitBRAWHRESULTString(rateStatus),
            @"sampleCountStatus": SpliceKitBRAWHRESULTString(countStatus),
            @"sampleSizeStatus": SpliceKitBRAWHRESULTString(sizeStatus),
        };
    }

    uint64_t remaining = startIndex < totalCount ? ((uint64_t)totalCount - startIndex) : 0;
    uint32_t readCount = (uint32_t)MIN((uint64_t)requestedCount, remaining);
    NSMutableDictionary *summary = [@{
        @"available": @YES,
        @"sampleRate": @(sampleRate),
        @"sampleCount": @(totalCount),
        @"sampleSize": @(sampleSize),
        @"startIndex": @(startIndex),
        @"requestedCount": @(requestedCount),
        @"returnedCount": @0,
        @"samples": @[],
    } mutableCopy];
    if (readCount == 0) return summary;

    std::vector<float> values((size_t)readCount * (size_t)sampleSize);
    uint32_t samplesRead = 0;
    HRESULT readStatus = motion->GetSampleRange(startIndex,
                                                readCount,
                                                values.data(),
                                                &samplesRead);
    if (readStatus != S_OK) {
        summary[@"available"] = @NO;
        summary[@"readStatus"] = SpliceKitBRAWHRESULTString(readStatus);
        return summary;
    }

    NSMutableArray *samples = [NSMutableArray arrayWithCapacity:samplesRead];
    for (uint32_t sampleIndex = 0; sampleIndex < samplesRead; sampleIndex++) {
        NSMutableArray *components = [NSMutableArray arrayWithCapacity:sampleSize];
        size_t base = (size_t)sampleIndex * (size_t)sampleSize;
        for (uint32_t component = 0; component < sampleSize; component++) {
            [components addObject:@(values[base + component])];
        }
        [samples addObject:components];
    }
    summary[@"returnedCount"] = @(samplesRead);
    summary[@"samples"] = samples;
    return summary;
}

SPLICEKIT_BRAW_EXTERN_C NSDictionary *SpliceKit_handleBRAWReadMotionSamples(NSDictionary *params) {
    uint64_t startIndex = [params[@"startIndex"] respondsToSelector:@selector(unsignedLongLongValue)]
        ? [params[@"startIndex"] unsignedLongLongValue]
        : 0;
    uint32_t requestedCount = 64;
    if ([params[@"sampleCount"] respondsToSelector:@selector(unsignedIntValue)]) {
        requestedCount = [params[@"sampleCount"] unsignedIntValue];
    } else if ([params[@"motionPreviewCount"] respondsToSelector:@selector(unsignedIntValue)]) {
        requestedCount = [params[@"motionPreviewCount"] unsignedIntValue];
    } else if ([params[@"maxSamples"] respondsToSelector:@selector(unsignedIntValue)]) {
        requestedCount = [params[@"maxSamples"] unsignedIntValue];
    }
    requestedCount = MAX((uint32_t)1, MIN(requestedCount, (uint32_t)4096));

    NSMutableArray<NSDictionary *> *skipped = [NSMutableArray array];
    NSArray<NSString *> *paths = SpliceKitBRAWResolveProbePaths(params, skipped);
    if (paths.count == 0) {
        return SpliceKitBRAWErrorResult(@"No .braw paths were resolved. Provide `path`/`handle`, or select a .braw clip in the active timeline.");
    }
    NSString *path = paths.firstObject;

    NSString *frameworkBinary = nil;
    NSString *frameworkLoadPath = nil;
    NSString *loadError = nil;
    IBlackmagicRawFactory *factory = SpliceKitBRAWCreateFactory(&frameworkBinary, &frameworkLoadPath, &loadError);
    if (!factory) {
        return SpliceKitBRAWErrorResult(loadError);
    }

    IBlackmagicRaw *codec = nullptr;
    IBlackmagicRawClip *clip = nullptr;
    HRESULT status = factory->CreateCodec(&codec);
    if (status != S_OK || !codec) {
        factory->Release();
        return SpliceKitBRAWErrorResult([NSString stringWithFormat:@"CreateCodec failed (%@)", SpliceKitBRAWHRESULTString(status)]);
    }

    status = codec->OpenClip((__bridge CFStringRef)path, &clip);
    if (status != S_OK || !clip) {
        codec->Release();
        factory->Release();
        return SpliceKitBRAWErrorResult([NSString stringWithFormat:@"OpenClip failed (%@)", SpliceKitBRAWHRESULTString(status)]);
    }

    IBlackmagicRawClipAccelerometerMotion *accelerometer = nullptr;
    IBlackmagicRawClipGyroscopeMotion *gyroscope = nullptr;
    NSDictionary *accelerometerInfo = nil;
    NSDictionary *gyroscopeInfo = nil;

    if (clip->QueryInterface(IID_IBlackmagicRawClipAccelerometerMotion, (LPVOID *)&accelerometer) == S_OK &&
        accelerometer) {
        accelerometerInfo = SpliceKitBRAWMotionDictionary(accelerometer, startIndex, requestedCount);
        accelerometer->Release();
    } else {
        accelerometerInfo = @{@"available": @NO};
    }

    if (clip->QueryInterface(IID_IBlackmagicRawClipGyroscopeMotion, (LPVOID *)&gyroscope) == S_OK &&
        gyroscope) {
        gyroscopeInfo = SpliceKitBRAWMotionDictionary(gyroscope, startIndex, requestedCount);
        gyroscope->Release();
    } else {
        gyroscopeInfo = @{@"available": @NO};
    }

    clip->Release();
    codec->Release();
    factory->Release();

    return @{
        @"status": @"ok",
        @"frameworkBinary": frameworkBinary ?: @"",
        @"frameworkLoadPath": frameworkLoadPath ?: @"",
        @"path": path ?: @"",
        @"skipped": skipped,
        @"accelerometer": accelerometerInfo ?: @{@"available": @NO},
        @"gyroscope": gyroscopeInfo ?: @{@"available": @NO},
    };
}

#endif
