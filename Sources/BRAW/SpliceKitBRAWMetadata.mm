//
//  SpliceKitBRAWMetadata.mm
//  Collects clip metadata, processing, audio, and sample decode diagnostics.
//

#import "SpliceKitBRAWInternal.h"

#if SPLICEKIT_HAS_BRAW_SDK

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

    SpliceKitBRAWDecodeContext decodeContext;
    SpliceKitBRAWDecodeCallback callback(&decodeContext);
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
            } else if (readJob) {
                readJob->Release();
            }
            codec->SetCallback(nullptr);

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

#endif
