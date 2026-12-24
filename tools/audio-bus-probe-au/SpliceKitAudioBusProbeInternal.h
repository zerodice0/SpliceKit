//
//  SpliceKitAudioBusProbeInternal.h
//  Defines the probe state shared by the AU interface and audio analysis.
//

#ifndef SpliceKitAudioBusProbeInternal_h
#define SpliceKitAudioBusProbeInternal_h

#include <AudioToolbox/AudioToolbox.h>
#include <CoreFoundation/CoreFoundation.h>
#include <math.h>
#include <pthread.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <limits.h>

#ifndef SKBP_PLUGIN_NAME
#define SKBP_PLUGIN_NAME "SpliceKit Audio Bus Probe"
#endif

#define SKBP_MAX_PROPERTY_LISTENERS 16

#define SKBP_MAX_SCRATCH_BUFFERS 16

#define SKBP_RECEIVE_WINDOW_NS 1000000000ULL

#define SKBP_AUDIO_THRESHOLD 0.00001

enum {
    kSKBPParamReceivingAudio = 0,
    kSKBPParamInputPeak = 1,
    kSKBPParamInputRMS = 2,
    kSKBPParamAverageRenderMs = 3,
    kSKBPParamMaxRenderMs = 4,
    kSKBPParamCPULoad = 5,
    kSKBPParamLastRenderAgeMs = 6,
    kSKBPParamRenderCount = 7,
    kSKBPParamLastFrames = 8,
    kSKBPParamResetStats = 9,
};

typedef struct {
    AudioUnitPropertyID propertyID;
    AudioUnitPropertyListenerProc proc;
    void *userData;
} SKBPPropertyListener;

typedef struct {
    AudioComponentInstance componentInstance;
    AURenderCallbackStruct inputCallback;
    bool hasInputCallback;
    AudioUnitConnection connection;
    bool hasConnection;
    AudioStreamBasicDescription inputFormat;
    AudioStreamBasicDescription outputFormat;
    UInt32 maxFramesPerSlice;
    UInt32 renderQuality;
    bool bypass;
    void *scratchBuffers[SKBP_MAX_SCRATCH_BUFFERS];
    UInt32 scratchBufferSizes[SKBP_MAX_SCRATCH_BUFFERS];
    SKBPPropertyListener propertyListeners[SKBP_MAX_PROPERTY_LISTENERS];
    UInt32 propertyListenerCount;
    atomic_bool stopWriter;
    bool writerStarted;
    pthread_t writerThread;

    atomic_uint_fast64_t renderCount;
    atomic_uint_fast64_t nonSilentRenderCount;
    atomic_uint_fast64_t silentRenderCount;
    atomic_uint_fast64_t totalFrames;
    atomic_uint_fast64_t maxFrames;
    atomic_uint_fast64_t lastFrames;
    atomic_uint_fast64_t totalRenderNanos;
    atomic_uint_fast64_t lastRenderNanos;
    atomic_uint_fast64_t maxRenderNanos;
    atomic_uint_fast64_t lastRenderAtNanos;
    atomic_uint_fast32_t lastChannels;
    atomic_int lastError;
    _Atomic double lastPeak;
    _Atomic double lastRMS;
    _Atomic double sampleRate;

    char metricsPath[PATH_MAX];
    char latestPath[PATH_MAX];
} SKBPState;

typedef struct {
    AudioComponentPlugInInterface interface;
    SKBPState state;
} SKBPPlugin;

static inline SKBPState *SKBPStateFromSelf(void *self)
{
    return self ? &((SKBPPlugin *)self)->state : NULL;
}

#pragma GCC visibility push(hidden)

// SpliceKitAudioBusProbeMetrics.c
uint64_t SKBPNowNanos(void);
void SKBPResetStats(SKBPState *state);
double SKBPParameterValue(SKBPState *state, AudioUnitParameterID inID);
OSStatus SKBPEnsureWritableBuffers(SKBPState *state, AudioBufferList *ioData, UInt32 inNumberFrames);
void SKBPAnalyzeAudio(SKBPState *state, AudioBufferList *ioData, UInt32 inNumberFrames);
void SKBPRecordRender(SKBPState *state, UInt32 inNumberFrames, uint64_t renderNanos);
void SKBPWriteStatus(SKBPState *state);
void *SKBPWriterMain(void *context);
void SKBPCopyAudioBufferList(AudioBufferList *output, const AudioBufferList *input);

#pragma GCC visibility pop

#ifndef SKBP_AU_SUBTYPE
#define SKBP_AU_SUBTYPE 'SkBP'
#endif

#ifndef SKBP_AU_MANUFACTURER
#define SKBP_AU_MANUFACTURER 'SpKt'
#endif

#pragma GCC visibility push(hidden)

// SpliceKitAudioBusProbe.c
AudioComponentMethod SKBPLookup(SInt16 selector);

// SpliceKitAudioBusProbeProperties.c
bool SKBPFormatIsUsable(const AudioStreamBasicDescription *format);
OSStatus SKBPGetPropertyInfo(void *self, AudioUnitPropertyID prop, AudioUnitScope scope,
    AudioUnitElement elem, UInt32 *outDataSize, Boolean *outWritable);
OSStatus SKBPGetProperty(void *self, AudioUnitPropertyID inID, AudioUnitScope inScope,
    AudioUnitElement inElement, void *outData, UInt32 *ioDataSize);
OSStatus SKBPSetProperty(void *self, AudioUnitPropertyID inID, AudioUnitScope inScope,
    AudioUnitElement inElement, const void *inData, UInt32 inDataSize);
OSStatus SKBPGetParameter(void *self, AudioUnitParameterID inID, AudioUnitScope inScope,
    AudioUnitElement inElement, AudioUnitParameterValue *outValue);
OSStatus SKBPSetParameter(void *self, AudioUnitParameterID inID, AudioUnitScope inScope,
    AudioUnitElement inElement, AudioUnitParameterValue inValue,
    UInt32 inBufferOffsetInFrames);

// SpliceKitAudioBusProbeRender.c
OSStatus SKBPReset(void *self, AudioUnitScope inScope, AudioUnitElement inElement);
OSStatus SKBPAddRenderNotify(void *self, AURenderCallback proc, void *userData);
OSStatus SKBPRemoveRenderNotify(void *self, AURenderCallback proc, void *userData);
OSStatus SKBPRender(void *self, AudioUnitRenderActionFlags *ioActionFlags,
    const AudioTimeStamp *inTimeStamp, UInt32 inOutputBusNumber,
    UInt32 inNumberFrames, AudioBufferList *ioData);
OSStatus SKBPProcess(void *self, AudioUnitRenderActionFlags *ioActionFlags,
    const AudioTimeStamp *inTimeStamp, UInt32 inNumberFrames,
    AudioBufferList *ioData);
OSStatus SKBPProcessMultiple(void *self, AudioUnitRenderActionFlags *ioActionFlags,
    const AudioTimeStamp *inTimeStamp, UInt32 inNumberFrames,
    UInt32 inNumberInputBufferLists,
    const AudioBufferList *const *inInputBufferLists,
    UInt32 inNumberOutputBufferLists,
    AudioBufferList *const *ioOutputBufferLists);

#pragma GCC visibility pop

#endif
