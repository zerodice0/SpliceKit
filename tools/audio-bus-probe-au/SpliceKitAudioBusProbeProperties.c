//
//  SpliceKitAudioBusProbeProperties.c
//  Handles Audio Unit property queries and exposes diagnostic parameters.
//

#include "SpliceKitAudioBusProbeInternal.h"

#define SKBP_PARAM_COUNT 10

bool SKBPFormatIsUsable(const AudioStreamBasicDescription *format)
{
    return format &&
           format->mSampleRate > 0.0 &&
           format->mFormatID == kAudioFormatLinearPCM &&
           format->mChannelsPerFrame > 0 &&
           format->mFramesPerPacket > 0 &&
           format->mBytesPerFrame > 0 &&
           format->mBytesPerPacket > 0 &&
           format->mBitsPerChannel > 0;
}

static bool SKBPIsGlobalScope(AudioUnitScope scope)
{
    return scope == kAudioUnitScope_Global;
}

static bool SKBPIsInputOrOutputScope(AudioUnitScope scope)
{
    return scope == kAudioUnitScope_Input || scope == kAudioUnitScope_Output;
}

static bool SKBPPropertyScopeIsValid(AudioUnitPropertyID prop, AudioUnitScope scope)
{
    switch (prop) {
        case kAudioUnitProperty_MakeConnection:
        case kAudioUnitProperty_SetRenderCallback:
            return scope == kAudioUnitScope_Input;
        case kAudioUnitProperty_SampleRate:
        case kAudioUnitProperty_StreamFormat:
        case kAudioUnitProperty_ElementCount:
            return SKBPIsInputOrOutputScope(scope);
        case kAudioUnitProperty_ClassInfo:
        case kAudioUnitProperty_ParameterList:
        case kAudioUnitProperty_ParameterInfo:
        case kAudioUnitProperty_FastDispatch:
        case kAudioUnitProperty_CPULoad:
        case kAudioUnitProperty_Latency:
        case kAudioUnitProperty_SupportedNumChannels:
        case kAudioUnitProperty_MaximumFramesPerSlice:
        case kAudioUnitProperty_TailTime:
        case kAudioUnitProperty_BypassEffect:
        case kAudioUnitProperty_LastRenderError:
        case kAudioUnitProperty_RenderQuality:
        case kAudioUnitProperty_PresentPreset:
            return SKBPIsGlobalScope(scope);
        default:
            return false;
    }
}

static void SKBPPutUInt32(CFMutableDictionaryRef dictionary, CFStringRef key, UInt32 value)
{
    CFNumberRef number = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &value);
    if (number) {
        CFDictionarySetValue(dictionary, key, number);
        CFRelease(number);
    }
}

static void SKBPNotifyPropertyChanged(SKBPState *state, AudioUnitPropertyID propertyID,
                                      AudioUnitScope scope, AudioUnitElement element)
{
    for (UInt32 index = 0; index < state->propertyListenerCount; index++) {
        SKBPPropertyListener listener = state->propertyListeners[index];
        if (listener.proc && listener.propertyID == propertyID) {
            listener.proc(listener.userData,
                          (AudioUnit)state->componentInstance,
                          propertyID,
                          scope,
                          element);
        }
    }
}

static UInt32 SKBPPropertySize(AudioUnitPropertyID prop)
{
    switch (prop) {
        case kAudioUnitProperty_ClassInfo:
            return sizeof(CFPropertyListRef);
        case kAudioUnitProperty_MakeConnection:
            return sizeof(AudioUnitConnection);
        case kAudioUnitProperty_SampleRate:
            return sizeof(Float64);
        case kAudioUnitProperty_ParameterList:
            return sizeof(AudioUnitParameterID) * SKBP_PARAM_COUNT;
        case kAudioUnitProperty_ParameterInfo:
            return sizeof(AudioUnitParameterInfo);
        case kAudioUnitProperty_FastDispatch:
            return sizeof(void *);
        case kAudioUnitProperty_PresentPreset:
            return sizeof(AUPreset);
        case kAudioUnitProperty_CPULoad:
        case kAudioUnitProperty_Latency:
        case kAudioUnitProperty_TailTime:
            return sizeof(Float64);
        case kAudioUnitProperty_StreamFormat:
            return sizeof(AudioStreamBasicDescription);
        case kAudioUnitProperty_ElementCount:
        case kAudioUnitProperty_MaximumFramesPerSlice:
        case kAudioUnitProperty_RenderQuality:
        case kAudioUnitProperty_BypassEffect:
        case kAudioUnitProperty_LastRenderError:
            return sizeof(UInt32);
        case kAudioUnitProperty_SupportedNumChannels:
            return sizeof(AUChannelInfo) * 2;
        case kAudioUnitProperty_SetRenderCallback:
            return sizeof(AURenderCallbackStruct);
        default:
            return 0;
    }
}

static bool SKBPPropertyWritable(AudioUnitPropertyID prop)
{
    switch (prop) {
        case kAudioUnitProperty_MakeConnection:
        case kAudioUnitProperty_SampleRate:
        case kAudioUnitProperty_StreamFormat:
        case kAudioUnitProperty_MaximumFramesPerSlice:
        case kAudioUnitProperty_RenderQuality:
        case kAudioUnitProperty_BypassEffect:
        case kAudioUnitProperty_SetRenderCallback:
        case kAudioUnitProperty_PresentPreset:
            return true;
        default:
            return false;
    }
}

OSStatus SKBPGetPropertyInfo(void *self, AudioUnitPropertyID prop, AudioUnitScope scope,
                                    AudioUnitElement elem, UInt32 *outDataSize, Boolean *outWritable)
{
    (void)self;
    (void)elem;
    if (!SKBPPropertyScopeIsValid(prop, scope)) {
        return kAudioUnitErr_InvalidProperty;
    }
    UInt32 size = SKBPPropertySize(prop);
    if (size == 0) {
        return kAudioUnitErr_InvalidProperty;
    }
    if (outDataSize) {
        *outDataSize = size;
    }
    if (outWritable) {
        *outWritable = SKBPPropertyWritable(prop);
    }
    return noErr;
}

static void SKBPSetParameterName(AudioUnitParameterInfo *info, const char *name, CFStringRef cfName)
{
    memset(info->name, 0, sizeof(info->name));
    strlcpy(info->name, name, sizeof(info->name));
    info->cfNameString = cfName;
    info->flags |= kAudioUnitParameterFlag_HasCFNameString;
}

static OSStatus SKBPFillParameterInfo(AudioUnitParameterID parameterID, AudioUnitParameterInfo *info)
{
    memset(info, 0, sizeof(*info));
    info->flags = kAudioUnitParameterFlag_IsReadable | kAudioUnitParameterFlag_MeterReadOnly |
                  kAudioUnitParameterFlag_IsHighResolution;
    info->minValue = 0.0f;
    info->defaultValue = 0.0f;
    info->maxValue = 1.0f;
    info->unit = kAudioUnitParameterUnit_Generic;

    switch (parameterID) {
        case kSKBPParamReceivingAudio:
            SKBPSetParameterName(info, "Receiving Audio", CFSTR("Receiving Audio"));
            info->unit = kAudioUnitParameterUnit_Boolean;
            break;
        case kSKBPParamInputPeak:
            SKBPSetParameterName(info, "Input Peak", CFSTR("Input Peak"));
            info->unit = kAudioUnitParameterUnit_LinearGain;
            break;
        case kSKBPParamInputRMS:
            SKBPSetParameterName(info, "Input RMS", CFSTR("Input RMS"));
            info->unit = kAudioUnitParameterUnit_LinearGain;
            break;
        case kSKBPParamAverageRenderMs:
            SKBPSetParameterName(info, "Avg Render ms", CFSTR("Avg Render ms"));
            info->unit = kAudioUnitParameterUnit_Milliseconds;
            info->maxValue = 100.0f;
            break;
        case kSKBPParamMaxRenderMs:
            SKBPSetParameterName(info, "Max Render ms", CFSTR("Max Render ms"));
            info->unit = kAudioUnitParameterUnit_Milliseconds;
            info->maxValue = 100.0f;
            break;
        case kSKBPParamCPULoad:
            SKBPSetParameterName(info, "CPU Load", CFSTR("CPU Load"));
            info->unit = kAudioUnitParameterUnit_Percent;
            break;
        case kSKBPParamLastRenderAgeMs:
            SKBPSetParameterName(info, "Last Render Age ms", CFSTR("Last Render Age ms"));
            info->unit = kAudioUnitParameterUnit_Milliseconds;
            info->minValue = -1.0f;
            info->maxValue = 10000.0f;
            break;
        case kSKBPParamRenderCount:
            SKBPSetParameterName(info, "Render Count", CFSTR("Render Count"));
            info->maxValue = 1000000000.0f;
            break;
        case kSKBPParamLastFrames:
            SKBPSetParameterName(info, "Last Frames", CFSTR("Last Frames"));
            info->unit = kAudioUnitParameterUnit_SampleFrames;
            info->maxValue = 65536.0f;
            break;
        case kSKBPParamResetStats:
            SKBPSetParameterName(info, "Reset Stats", CFSTR("Reset Stats"));
            info->unit = kAudioUnitParameterUnit_Boolean;
            info->flags = kAudioUnitParameterFlag_IsReadable | kAudioUnitParameterFlag_IsWritable |
                          kAudioUnitParameterFlag_HasCFNameString;
            break;
        default:
            return kAudioUnitErr_InvalidParameter;
    }
    return noErr;
}

OSStatus SKBPGetProperty(void *self, AudioUnitPropertyID inID, AudioUnitScope inScope,
                                AudioUnitElement inElement, void *outData, UInt32 *ioDataSize)
{
    SKBPState *state = SKBPStateFromSelf(self);
    if (!state || !outData || !ioDataSize) {
        return kAudioUnitErr_InvalidPropertyValue;
    }
    if (!SKBPPropertyScopeIsValid(inID, inScope)) {
        return kAudioUnitErr_InvalidProperty;
    }

    UInt32 expectedSize = SKBPPropertySize(inID);
    if (expectedSize == 0 || *ioDataSize < expectedSize) {
        return kAudioUnitErr_InvalidProperty;
    }

    switch (inID) {
        case kAudioUnitProperty_ClassInfo: {
            CFMutableDictionaryRef info = CFDictionaryCreateMutable(kCFAllocatorDefault, 0,
                                                                    &kCFTypeDictionaryKeyCallBacks,
                                                                    &kCFTypeDictionaryValueCallBacks);
            if (info) {
                SKBPPutUInt32(info, CFSTR(kAUPresetVersionKey), 1);
                SKBPPutUInt32(info, CFSTR(kAUPresetTypeKey), kAudioUnitType_Effect);
                SKBPPutUInt32(info, CFSTR(kAUPresetSubtypeKey), SKBP_AU_SUBTYPE);
                SKBPPutUInt32(info, CFSTR(kAUPresetManufacturerKey), SKBP_AU_MANUFACTURER);
                SKBPPutUInt32(info, CFSTR(kAUPresetNumberKey), 0);
                CFStringRef pluginName = CFStringCreateWithCString(NULL, SKBP_PLUGIN_NAME, kCFStringEncodingUTF8);
                if (pluginName) {
                    CFDictionarySetValue(info, CFSTR(kAUPresetNameKey), pluginName);
                    CFRelease(pluginName);
                }
                CFDictionarySetValue(info, CFSTR(kAUPresetDataKey), CFSTR("audio-bus-diagnostics"));
            }
            *(CFPropertyListRef *)outData = info;
            *ioDataSize = sizeof(CFPropertyListRef);
            return noErr;
        }
        case kAudioUnitProperty_SampleRate: {
            *(Float64 *)outData = atomic_load(&state->sampleRate);
            *ioDataSize = sizeof(Float64);
            return noErr;
        }
        case kAudioUnitProperty_ParameterList: {
            AudioUnitParameterID *ids = (AudioUnitParameterID *)outData;
            for (AudioUnitParameterID id = 0; id < SKBP_PARAM_COUNT; id++) {
                ids[id] = id;
            }
            *ioDataSize = sizeof(AudioUnitParameterID) * SKBP_PARAM_COUNT;
            return noErr;
        }
        case kAudioUnitProperty_ParameterInfo:
            *ioDataSize = sizeof(AudioUnitParameterInfo);
            return SKBPFillParameterInfo(inElement, (AudioUnitParameterInfo *)outData);
        case kAudioUnitProperty_FastDispatch:
            *(void **)outData = (void *)SKBPLookup((SInt16)inElement);
            *ioDataSize = sizeof(void *);
            return noErr;
        case kAudioUnitProperty_CPULoad: {
            *(Float64 *)outData = SKBPParameterValue(state, kSKBPParamCPULoad);
            *ioDataSize = sizeof(Float64);
            return noErr;
        }
        case kAudioUnitProperty_StreamFormat:
            *(AudioStreamBasicDescription *)outData =
                inScope == kAudioUnitScope_Input ? state->inputFormat : state->outputFormat;
            *ioDataSize = sizeof(AudioStreamBasicDescription);
            return noErr;
        case kAudioUnitProperty_ElementCount:
            *(UInt32 *)outData = 1;
            *ioDataSize = sizeof(UInt32);
            return noErr;
        case kAudioUnitProperty_Latency:
        case kAudioUnitProperty_TailTime:
            *(Float64 *)outData = 0.0;
            *ioDataSize = sizeof(Float64);
            return noErr;
        case kAudioUnitProperty_SupportedNumChannels: {
            AUChannelInfo *channels = (AUChannelInfo *)outData;
            channels[0] = (AUChannelInfo){1, 1};
            channels[1] = (AUChannelInfo){2, 2};
            *ioDataSize = sizeof(AUChannelInfo) * 2;
            return noErr;
        }
        case kAudioUnitProperty_MaximumFramesPerSlice:
            *(UInt32 *)outData = state->maxFramesPerSlice;
            *ioDataSize = sizeof(UInt32);
            return noErr;
        case kAudioUnitProperty_RenderQuality:
            *(UInt32 *)outData = state->renderQuality;
            *ioDataSize = sizeof(UInt32);
            return noErr;
        case kAudioUnitProperty_BypassEffect:
            *(UInt32 *)outData = state->bypass ? 1 : 0;
            *ioDataSize = sizeof(UInt32);
            return noErr;
        case kAudioUnitProperty_LastRenderError:
            *(UInt32 *)outData = (UInt32)atomic_load(&state->lastError);
            *ioDataSize = sizeof(UInt32);
            return noErr;
        case kAudioUnitProperty_PresentPreset: {
            AUPreset *preset = (AUPreset *)outData;
            preset->presetNumber = 0;
            preset->presetName = CFRetain(CFSTR("Default"));
            *ioDataSize = sizeof(AUPreset);
            return noErr;
        }
        default:
            return kAudioUnitErr_InvalidProperty;
    }
}

OSStatus SKBPSetProperty(void *self, AudioUnitPropertyID inID, AudioUnitScope inScope,
                                AudioUnitElement inElement, const void *inData, UInt32 inDataSize)
{
    SKBPState *state = SKBPStateFromSelf(self);
    if (!state || !inData) {
        return kAudioUnitErr_InvalidPropertyValue;
    }
    if (!SKBPPropertyScopeIsValid(inID, inScope)) {
        return kAudioUnitErr_InvalidProperty;
    }

    switch (inID) {
        case kAudioUnitProperty_MakeConnection:
            if (inDataSize < sizeof(AudioUnitConnection)) {
                return kAudioUnitErr_InvalidPropertyValue;
            }
            state->connection = *(const AudioUnitConnection *)inData;
            state->hasConnection = state->connection.sourceAudioUnit != NULL;
            return noErr;
        case kAudioUnitProperty_SampleRate:
            if (inDataSize < sizeof(Float64) || *(const Float64 *)inData <= 0.0) {
                return kAudioUnitErr_InvalidPropertyValue;
            }
            state->inputFormat.mSampleRate = *(const Float64 *)inData;
            state->outputFormat.mSampleRate = *(const Float64 *)inData;
            atomic_store(&state->sampleRate, *(const Float64 *)inData);
            return noErr;
        case kAudioUnitProperty_StreamFormat:
            if (inDataSize < sizeof(AudioStreamBasicDescription)) {
                return kAudioUnitErr_InvalidPropertyValue;
            }
            if (!SKBPFormatIsUsable((const AudioStreamBasicDescription *)inData)) {
                return kAudioUnitErr_FormatNotSupported;
            }
            UInt32 newChannels = ((const AudioStreamBasicDescription *)inData)->mChannelsPerFrame;
            if (newChannels != 1 && newChannels != 2) {
                return kAudioUnitErr_FormatNotSupported;
            }
            if (inScope == kAudioUnitScope_Input) {
                state->inputFormat = *(const AudioStreamBasicDescription *)inData;
            } else if (inScope == kAudioUnitScope_Output) {
                state->outputFormat = *(const AudioStreamBasicDescription *)inData;
                if (state->outputFormat.mSampleRate > 0.0) {
                    atomic_store(&state->sampleRate, state->outputFormat.mSampleRate);
                }
            } else {
                state->inputFormat = *(const AudioStreamBasicDescription *)inData;
                state->outputFormat = *(const AudioStreamBasicDescription *)inData;
                if (state->outputFormat.mSampleRate > 0.0) {
                    atomic_store(&state->sampleRate, state->outputFormat.mSampleRate);
                }
            }
            return noErr;
        case kAudioUnitProperty_MaximumFramesPerSlice:
            if (inDataSize < sizeof(UInt32)) {
                return kAudioUnitErr_InvalidPropertyValue;
            }
            state->maxFramesPerSlice = *(const UInt32 *)inData;
            SKBPNotifyPropertyChanged(state, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0);
            return noErr;
        case kAudioUnitProperty_RenderQuality:
            if (inDataSize < sizeof(UInt32)) {
                return kAudioUnitErr_InvalidPropertyValue;
            }
            state->renderQuality = *(const UInt32 *)inData;
            return noErr;
        case kAudioUnitProperty_BypassEffect:
            if (inDataSize < sizeof(UInt32)) {
                return kAudioUnitErr_InvalidPropertyValue;
            }
            state->bypass = (*(const UInt32 *)inData) != 0;
            return noErr;
        case kAudioUnitProperty_SetRenderCallback:
            if (inElement != 0 || inDataSize < sizeof(AURenderCallbackStruct)) {
                return kAudioUnitErr_InvalidPropertyValue;
            }
            state->inputCallback = *(const AURenderCallbackStruct *)inData;
            state->hasInputCallback = state->inputCallback.inputProc != NULL;
            return noErr;
        case kAudioUnitProperty_PresentPreset:
            if (inDataSize < sizeof(AUPreset)) {
                return kAudioUnitErr_InvalidPropertyValue;
            }
            return noErr;
        default:
            return kAudioUnitErr_InvalidProperty;
    }
}

OSStatus SKBPGetParameter(void *self, AudioUnitParameterID inID, AudioUnitScope inScope,
                                 AudioUnitElement inElement, AudioUnitParameterValue *outValue)
{
    (void)inScope;
    (void)inElement;
    SKBPState *state = SKBPStateFromSelf(self);
    if (!state || !outValue || inID >= SKBP_PARAM_COUNT) {
        return kAudioUnitErr_InvalidParameter;
    }
    *outValue = (AudioUnitParameterValue)SKBPParameterValue(state, inID);
    return noErr;
}

OSStatus SKBPSetParameter(void *self, AudioUnitParameterID inID, AudioUnitScope inScope,
                                 AudioUnitElement inElement, AudioUnitParameterValue inValue,
                                 UInt32 inBufferOffsetInFrames)
{
    (void)inScope;
    (void)inElement;
    (void)inBufferOffsetInFrames;
    SKBPState *state = SKBPStateFromSelf(self);
    if (!state || inID >= SKBP_PARAM_COUNT) {
        return kAudioUnitErr_InvalidParameter;
    }
    if (inID == kSKBPParamResetStats && inValue > 0.5f) {
        SKBPResetStats(state);
        return noErr;
    }
    return inID == kSKBPParamResetStats ? noErr : kAudioUnitErr_InvalidParameter;
}
