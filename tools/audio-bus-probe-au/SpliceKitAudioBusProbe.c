//
//  SpliceKitAudioBusProbe.c
//  Registers the AUv2 pass-through probe and dispatches lifecycle and selector calls.
//

#include "SpliceKitAudioBusProbeInternal.h"

#ifndef SKBP_METRICS_BASENAME
#define SKBP_METRICS_BASENAME "splicekit-audio-bus-probe"
#endif

static OSStatus SKBPRemovePropertyListenerWithUserData(void *self, AudioUnitPropertyID prop,
                                                       AudioUnitPropertyListenerProc proc,
                                                       void *userData);

static void SKBPDefaultFormat(AudioStreamBasicDescription *format)
{
    memset(format, 0, sizeof(*format));
    format->mSampleRate = 48000.0;
    format->mFormatID = kAudioFormatLinearPCM;
    format->mFormatFlags = kAudioFormatFlagsNativeFloatPacked | kAudioFormatFlagIsNonInterleaved;
    format->mBytesPerPacket = sizeof(float);
    format->mFramesPerPacket = 1;
    format->mBytesPerFrame = sizeof(float);
    format->mChannelsPerFrame = 2;
    format->mBitsPerChannel = 32;
}

static OSStatus SKBPOpen(void *self, AudioComponentInstance mInstance)
{
    SKBPState *state = SKBPStateFromSelf(self);
    if (!state) {
        return kAudioUnitErr_Uninitialized;
    }
    memset(state, 0, sizeof(*state));

    state->componentInstance = mInstance;
    state->maxFramesPerSlice = 4096;
    state->renderQuality = kRenderQuality_Max;
    SKBPDefaultFormat(&state->inputFormat);
    SKBPDefaultFormat(&state->outputFormat);
    atomic_init(&state->sampleRate, state->outputFormat.mSampleRate);
    atomic_init(&state->stopWriter, false);
    snprintf(state->metricsPath, sizeof(state->metricsPath),
             "/tmp/%s-%d-%p.json", SKBP_METRICS_BASENAME, getpid(), (void *)state);
    snprintf(state->latestPath, sizeof(state->latestPath), "/tmp/%s-latest.json", SKBP_METRICS_BASENAME);
    SKBPResetStats(state);

    if (pthread_create(&state->writerThread, NULL, SKBPWriterMain, state) == 0) {
        state->writerStarted = true;
    }
    return noErr;
}

static OSStatus SKBPClose(void *self)
{
    SKBPState *state = SKBPStateFromSelf(self);
    if (!state) {
        return noErr;
    }
    atomic_store(&state->stopWriter, true);
    if (state->writerStarted) {
        pthread_join(state->writerThread, NULL);
        state->writerStarted = false;
    }
    SKBPWriteStatus(state);
    for (UInt32 index = 0; index < SKBP_MAX_SCRATCH_BUFFERS; index++) {
        free(state->scratchBuffers[index]);
        state->scratchBuffers[index] = NULL;
        state->scratchBufferSizes[index] = 0;
    }
    return noErr;
}

static OSStatus SKBPInitialize(void *self)
{
    SKBPState *state = SKBPStateFromSelf(self);
    if (!state) {
        return kAudioUnitErr_Uninitialized;
    }
    if (!SKBPFormatIsUsable(&state->inputFormat) ||
        !SKBPFormatIsUsable(&state->outputFormat) ||
        state->inputFormat.mChannelsPerFrame != state->outputFormat.mChannelsPerFrame ||
        (state->inputFormat.mChannelsPerFrame != 1 && state->inputFormat.mChannelsPerFrame != 2) ||
        (state->outputFormat.mChannelsPerFrame != 1 && state->outputFormat.mChannelsPerFrame != 2) ||
        state->inputFormat.mSampleRate != state->outputFormat.mSampleRate) {
        atomic_store(&state->lastError, kAudioUnitErr_FormatNotSupported);
        return kAudioUnitErr_FormatNotSupported;
    }
    atomic_store(&state->lastError, noErr);
    return noErr;
}

static OSStatus SKBPUninitialize(void *self)
{
    (void)self;
    return noErr;
}

static OSStatus SKBPAddPropertyListener(void *self, AudioUnitPropertyID prop,
                                        AudioUnitPropertyListenerProc proc, void *userData)
{
    SKBPState *state = SKBPStateFromSelf(self);
    if (!state || !proc) {
        return kAudioUnitErr_InvalidPropertyValue;
    }
    if (state->propertyListenerCount >= SKBP_MAX_PROPERTY_LISTENERS) {
        return kAudioUnitErr_InvalidPropertyValue;
    }
    state->propertyListeners[state->propertyListenerCount++] = (SKBPPropertyListener){
        .propertyID = prop,
        .proc = proc,
        .userData = userData,
    };
    return noErr;
}

static OSStatus SKBPRemovePropertyListener(void *self, AudioUnitPropertyID prop,
                                           AudioUnitPropertyListenerProc proc)
{
    return SKBPRemovePropertyListenerWithUserData(self, prop, proc, NULL);
}

static OSStatus SKBPRemovePropertyListenerWithUserData(void *self, AudioUnitPropertyID prop,
                                                       AudioUnitPropertyListenerProc proc,
                                                       void *userData)
{
    SKBPState *state = SKBPStateFromSelf(self);
    if (!state) {
        return noErr;
    }
    for (UInt32 index = 0; index < state->propertyListenerCount; index++) {
        SKBPPropertyListener listener = state->propertyListeners[index];
        bool userDataMatches = userData == NULL || listener.userData == userData;
        if (listener.propertyID == prop && listener.proc == proc && userDataMatches) {
            for (UInt32 move = index + 1; move < state->propertyListenerCount; move++) {
                state->propertyListeners[move - 1] = state->propertyListeners[move];
            }
            state->propertyListenerCount--;
            break;
        }
    }
    return noErr;
}

AudioComponentMethod SKBPLookup(SInt16 selector)
{
    switch (selector) {
        case kAudioUnitInitializeSelect:
            return (AudioComponentMethod)SKBPInitialize;
        case kAudioUnitUninitializeSelect:
            return (AudioComponentMethod)SKBPUninitialize;
        case kAudioUnitGetPropertyInfoSelect:
            return (AudioComponentMethod)SKBPGetPropertyInfo;
        case kAudioUnitGetPropertySelect:
            return (AudioComponentMethod)SKBPGetProperty;
        case kAudioUnitSetPropertySelect:
            return (AudioComponentMethod)SKBPSetProperty;
        case kAudioUnitAddPropertyListenerSelect:
            return (AudioComponentMethod)SKBPAddPropertyListener;
        case kAudioUnitRemovePropertyListenerSelect:
            return (AudioComponentMethod)SKBPRemovePropertyListener;
        case kAudioUnitRemovePropertyListenerWithUserDataSelect:
            return (AudioComponentMethod)SKBPRemovePropertyListenerWithUserData;
        case kAudioUnitAddRenderNotifySelect:
            return (AudioComponentMethod)SKBPAddRenderNotify;
        case kAudioUnitRemoveRenderNotifySelect:
            return (AudioComponentMethod)SKBPRemoveRenderNotify;
        case kAudioUnitGetParameterSelect:
            return (AudioComponentMethod)SKBPGetParameter;
        case kAudioUnitSetParameterSelect:
            return (AudioComponentMethod)SKBPSetParameter;
        case kAudioUnitRenderSelect:
            return (AudioComponentMethod)SKBPRender;
        case kAudioUnitResetSelect:
            return (AudioComponentMethod)SKBPReset;
        case kAudioUnitProcessSelect:
            return (AudioComponentMethod)SKBPProcess;
        case kAudioUnitProcessMultipleSelect:
            return (AudioComponentMethod)SKBPProcessMultiple;
        default:
            return NULL;
    }
}

__attribute__((visibility("default")))
AudioComponentPlugInInterface *SpliceKitAudioBusProbeFactory(const AudioComponentDescription *inDesc)
{
    (void)inDesc;
    SKBPPlugin *plugin = (SKBPPlugin *)calloc(1, sizeof(SKBPPlugin));
    if (!plugin) {
        return NULL;
    }
    plugin->interface.Open = SKBPOpen;
    plugin->interface.Close = SKBPClose;
    plugin->interface.Lookup = SKBPLookup;
    plugin->interface.reserved = NULL;
    return &plugin->interface;
}
