//
//  BRAWMERAWProcessorProbe.mm
//  Reads seed adjustments from clip and frame attributes through the BRAW SDK.
//

#import "BRAWMERAWProcessorInternal.h"
#include <memory>

namespace {

static BOOL BRAWMERAWVariantToDouble(const Variant &value, double *outValue)
{
    if (!outValue) {
        return NO;
    }

    switch (value.vt) {
        case blackmagicRawVariantTypeU8:
        case blackmagicRawVariantTypeU16:
            *outValue = value.uiVal;
            return YES;
        case blackmagicRawVariantTypeS16:
            *outValue = value.iVal;
            return YES;
        case blackmagicRawVariantTypeS32:
            *outValue = value.intVal;
            return YES;
        case blackmagicRawVariantTypeU32:
            *outValue = value.uintVal;
            return YES;
        case blackmagicRawVariantTypeFloat32:
            *outValue = value.fltVal;
            return YES;
        case blackmagicRawVariantTypeFloat64:
            *outValue = value.dblVal;
            return YES;
        default:
            return NO;
    }
}

static void BRAWMERAWClampSeed(BRAWMERAWNumericSeed &seed)
{
    if (!seed.hasRange || !seed.hasCurrent) {
        return;
    }
    if (seed.current < seed.minimum) {
        seed.current = seed.minimum;
    } else if (seed.current > seed.maximum) {
        seed.current = seed.maximum;
    }
}

static void BRAWMERAWApplyClipAttributeSeed(IBlackmagicRawClipProcessingAttributes *attributes,
                                            BlackmagicRawClipProcessingAttribute attribute,
                                            BRAWMERAWNumericSeed *seed)
{
    if (!attributes || !seed) {
        return;
    }

    Variant current = {};
    Variant minimum = {};
    Variant maximum = {};
    if (VariantInit(&current) != S_OK || VariantInit(&minimum) != S_OK || VariantInit(&maximum) != S_OK) {
        VariantClear(&current);
        VariantClear(&minimum);
        VariantClear(&maximum);
        return;
    }

    if (attributes->GetClipAttribute(attribute, &current) == S_OK) {
        double value = 0.0;
        if (BRAWMERAWVariantToDouble(current, &value)) {
            seed->hasCurrent = true;
            seed->current = value;
        }
    }

    bool readOnly = false;
    if (attributes->GetClipAttributeRange(attribute, &minimum, &maximum, &readOnly) == S_OK) {
        double minValue = 0.0;
        double maxValue = 0.0;
        if (BRAWMERAWVariantToDouble(minimum, &minValue) &&
            BRAWMERAWVariantToDouble(maximum, &maxValue)) {
            seed->hasRange = true;
            seed->minimum = minValue;
            seed->maximum = maxValue;
            seed->readOnly = readOnly;
        }
    }

    VariantClear(&current);
    VariantClear(&minimum);
    VariantClear(&maximum);
    BRAWMERAWClampSeed(*seed);
}

static void BRAWMERAWApplyFrameAttributeSeed(IBlackmagicRawFrameProcessingAttributes *attributes,
                                             BlackmagicRawFrameProcessingAttribute attribute,
                                             BRAWMERAWNumericSeed *seed)
{
    if (!attributes || !seed) {
        return;
    }

    Variant current = {};
    Variant minimum = {};
    Variant maximum = {};
    if (VariantInit(&current) != S_OK || VariantInit(&minimum) != S_OK || VariantInit(&maximum) != S_OK) {
        VariantClear(&current);
        VariantClear(&minimum);
        VariantClear(&maximum);
        return;
    }

    if (attributes->GetFrameAttribute(attribute, &current) == S_OK) {
        double value = 0.0;
        if (BRAWMERAWVariantToDouble(current, &value)) {
            seed->hasCurrent = true;
            seed->current = value;
        }
    }

    bool readOnly = false;
    if (attributes->GetFrameAttributeRange(attribute, &minimum, &maximum, &readOnly) == S_OK) {
        double minValue = 0.0;
        double maxValue = 0.0;
        if (BRAWMERAWVariantToDouble(minimum, &minValue) &&
            BRAWMERAWVariantToDouble(maximum, &maxValue)) {
            seed->hasRange = true;
            seed->minimum = minValue;
            seed->maximum = maxValue;
            seed->readOnly = readOnly;
        }
    }

    VariantClear(&current);
    VariantClear(&minimum);
    VariantClear(&maximum);
    BRAWMERAWClampSeed(*seed);
}

class BRAWMERAWFrameProbeCallback final : public IBlackmagicRawCallback {
public:
    explicit BRAWMERAWFrameProbeCallback(const BRAWMERAWProbeResult &seed)
    : _semaphore(dispatch_semaphore_create(0))
    {
        _frameResult.iso = seed.iso;
        _frameResult.kelvin = seed.kelvin;
        _frameResult.tint = seed.tint;
        _frameResult.exposure = seed.exposure;
    }

    void copyFrameResultTo(BRAWMERAWProbeResult &result) const
    {
        result.frameRead = _frameResult.frameRead;
        result.iso = _frameResult.iso;
        result.kelvin = _frameResult.kelvin;
        result.tint = _frameResult.tint;
        result.exposure = _frameResult.exposure;
        result.error = _frameResult.error;
    }

    dispatch_semaphore_t semaphore() const
    {
        return _semaphore;
    }

    void ReadComplete(IBlackmagicRawJob *job, HRESULT result, IBlackmagicRawFrame *frame) override
    {
        _frameResult.frameRead = (result == S_OK && frame);
        if (result == S_OK && frame) {
            IBlackmagicRawFrameProcessingAttributes *attributes = nullptr;
            if (frame->CloneFrameProcessingAttributes(&attributes) == S_OK && attributes) {
                BRAWMERAWApplyFrameAttributeSeed(attributes, blackmagicRawFrameProcessingAttributeISO, &_frameResult.iso);
                BRAWMERAWApplyFrameAttributeSeed(attributes, blackmagicRawFrameProcessingAttributeWhiteBalanceKelvin, &_frameResult.kelvin);
                BRAWMERAWApplyFrameAttributeSeed(attributes, blackmagicRawFrameProcessingAttributeWhiteBalanceTint, &_frameResult.tint);
                BRAWMERAWApplyFrameAttributeSeed(attributes, blackmagicRawFrameProcessingAttributeExposure, &_frameResult.exposure);
                attributes->Release();
            } else {
                _frameResult.error = "CloneFrameProcessingAttributes failed";
            }
        } else {
            _frameResult.error = "CreateJobReadFrame failed";
        }

        if (job) {
            job->Release();
        }
        dispatch_semaphore_signal(_semaphore);
    }

    void DecodeComplete(IBlackmagicRawJob *, HRESULT) override {}
    void ProcessComplete(IBlackmagicRawJob *, HRESULT, IBlackmagicRawProcessedImage *) override {}
    void TrimProgress(IBlackmagicRawJob *, float) override {}
    void TrimComplete(IBlackmagicRawJob *, HRESULT) override {}
    void SidecarMetadataParseWarning(IBlackmagicRawClip *, CFStringRef, uint32_t, CFStringRef) override {}
    void SidecarMetadataParseError(IBlackmagicRawClip *, CFStringRef, uint32_t, CFStringRef) override {}
    void PreparePipelineComplete(void *, HRESULT) override {}

    HRESULT STDMETHODCALLTYPE QueryInterface(REFIID, LPVOID *) override { return E_NOINTERFACE; }
    ULONG STDMETHODCALLTYPE AddRef(void) override { return 1; }
    ULONG STDMETHODCALLTYPE Release(void) override { return 1; }

private:
    BRAWMERAWProbeResult _frameResult;
    dispatch_semaphore_t _semaphore;
};

} // namespace

BOOL BRAWMERAWProbeSDK(NSString *clipPath, BRAWMERAWProbeResult *probeResult)
{
#if !SPLICEKIT_BRAW_SDK_AVAILABLE
    if (probeResult && probeResult->error.empty()) {
        probeResult->error = "BRAW SDK headers unavailable at build time";
    }
    return NO;
#else
    if (!clipPath.length || !probeResult) {
        return NO;
    }

    std::string createFactoryError;
    IBlackmagicRawFactory *factory = SpliceKitBRAW::CreateFactory(createFactoryError);
    if (!factory) {
        probeResult->error = createFactoryError.empty() ? "CreateFactory failed" : createFactoryError;
        return NO;
    }

    IBlackmagicRaw *codec = nullptr;
    IBlackmagicRawConfiguration *configuration = nullptr;
    IBlackmagicRawClip *clip = nullptr;
    IBlackmagicRawClipProcessingAttributes *clipAttributes = nullptr;
    IBlackmagicRawJob *readJob = nullptr;
    BOOL success = NO;
    bool submitted = false;

    std::shared_ptr<BRAWMERAWFrameProbeCallback> callback;

    do {
        HRESULT status = factory->CreateCodec(&codec);
        if (status != S_OK || !codec) {
            probeResult->error = [[SpliceKitBRAW::DescribeHRESULT(status) stringByAppendingString:@" CreateCodec failed"] UTF8String];
            break;
        }

        if (codec->QueryInterface(IID_IBlackmagicRawConfiguration, (LPVOID *)&configuration) == S_OK && configuration) {
            configuration->SetPipeline(blackmagicRawPipelineCPU, nullptr, nullptr);
        }

        status = codec->OpenClip((__bridge CFStringRef)clipPath, &clip);
        if (status != S_OK || !clip) {
            probeResult->error = [[SpliceKitBRAW::DescribeHRESULT(status) stringByAppendingString:@" OpenClip failed"] UTF8String];
            break;
        }
        probeResult->clipOpened = true;

        if (clip->CloneClipProcessingAttributes(&clipAttributes) == S_OK && clipAttributes) {
            BRAWMERAWApplyClipAttributeSeed(clipAttributes, blackmagicRawClipProcessingAttributeToneCurveSaturation, &probeResult->saturation);
            BRAWMERAWApplyClipAttributeSeed(clipAttributes, blackmagicRawClipProcessingAttributeToneCurveContrast, &probeResult->contrast);
            BRAWMERAWApplyClipAttributeSeed(clipAttributes, blackmagicRawClipProcessingAttributeToneCurveHighlights, &probeResult->highlights);
            BRAWMERAWApplyClipAttributeSeed(clipAttributes, blackmagicRawClipProcessingAttributeToneCurveShadows, &probeResult->shadows);

            uint32_t isoValues[64] = {0};
            uint32_t isoCount = sizeof(isoValues) / sizeof(isoValues[0]);
            bool isoReadOnly = false;
            if (clipAttributes->GetISOList(isoValues, &isoCount, &isoReadOnly) == S_OK && isoCount > 0) {
                probeResult->isoList.assign(isoValues, isoValues + isoCount);
                std::sort(probeResult->isoList.begin(), probeResult->isoList.end());
                probeResult->iso.hasRange = true;
                probeResult->iso.minimum = probeResult->isoList.front();
                probeResult->iso.maximum = probeResult->isoList.back();
                probeResult->iso.readOnly = isoReadOnly;
            }
        }

        callback = std::make_shared<BRAWMERAWFrameProbeCallback>(*probeResult);
        status = codec->SetCallback(callback.get());
        if (status != S_OK) {
            probeResult->error = [[SpliceKitBRAW::DescribeHRESULT(status) stringByAppendingString:@" SetCallback failed"] UTF8String];
            break;
        }

        status = clip->CreateJobReadFrame(0, &readJob);
        if (status != S_OK || !readJob) {
            probeResult->error = [[SpliceKitBRAW::DescribeHRESULT(status) stringByAppendingString:@" CreateJobReadFrame failed"] UTF8String];
            break;
        }

        status = readJob->Submit();
        if (status != S_OK) {
            probeResult->error = [[SpliceKitBRAW::DescribeHRESULT(status) stringByAppendingString:@" CreateJobReadFrame submit failed"] UTF8String];
            break;
        }

        readJob = nullptr;
        submitted = true;
        if (dispatch_semaphore_wait(callback->semaphore(), dispatch_time(DISPATCH_TIME_NOW, 5LL * NSEC_PER_SEC)) != 0) {
            probeResult->error = "CreateJobReadFrame timed out";
            break;
        }

        callback->copyFrameResultTo(*probeResult);
        success = probeResult->clipOpened;
    } while (false);

    if (clipAttributes) clipAttributes->Release();
    if (readJob) readJob->Release();

    dispatch_block_t releaseSDK = ^{
        if (submitted) codec->FlushJobs();
        if (codec) codec->SetCallback(nullptr);
        if (clip) clip->Release();
        if (configuration) configuration->Release();
        if (codec) codec->Release();
        factory->Release();
        (void)callback; // Keep the callback alive through SDK teardown.
    };
    if (submitted) dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), releaseSDK);
    else releaseSDK();
    return success;
#endif
}
