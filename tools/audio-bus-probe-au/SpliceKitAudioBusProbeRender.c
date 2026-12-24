//
//  SpliceKitAudioBusProbeRender.c
//  Processes audio and records metrics through render and process callbacks.
//

#include "SpliceKitAudioBusProbeInternal.h"

OSStatus SKBPReset(void *self, AudioUnitScope inScope, AudioUnitElement inElement)
{
    (void)inScope;
    (void)inElement;
    SKBPState *state = SKBPStateFromSelf(self);
    if (state) {
        SKBPResetStats(state);
    }
    return noErr;
}

OSStatus SKBPAddRenderNotify(void *self, AURenderCallback proc, void *userData)
{
    (void)self;
    (void)proc;
    (void)userData;
    return noErr;
}

OSStatus SKBPRemoveRenderNotify(void *self, AURenderCallback proc, void *userData)
{
    (void)self;
    (void)proc;
    (void)userData;
    return noErr;
}

OSStatus SKBPRender(void *self, AudioUnitRenderActionFlags *ioActionFlags,
                           const AudioTimeStamp *inTimeStamp, UInt32 inOutputBusNumber,
                           UInt32 inNumberFrames, AudioBufferList *ioData)
{
    SKBPState *state = SKBPStateFromSelf(self);
    if (!state) {
        return kAudioUnitErr_Uninitialized;
    }

    uint64_t start = SKBPNowNanos();
    OSStatus status = noErr;

    if (state->hasInputCallback) {
        status = SKBPEnsureWritableBuffers(state, ioData, inNumberFrames);
        if (status != noErr) {
            atomic_store(&state->lastError, status);
            SKBPRecordRender(state, inNumberFrames, SKBPNowNanos() - start);
            return status;
        }
        status = state->inputCallback.inputProc(state->inputCallback.inputProcRefCon,
                                                ioActionFlags,
                                                inTimeStamp,
                                                0,
                                                inNumberFrames,
                                                ioData);
    } else if (state->hasConnection) {
        status = SKBPEnsureWritableBuffers(state, ioData, inNumberFrames);
        if (status != noErr) {
            atomic_store(&state->lastError, status);
            SKBPRecordRender(state, inNumberFrames, SKBPNowNanos() - start);
            return status;
        }
        status = AudioUnitRender(state->connection.sourceAudioUnit,
                                 ioActionFlags,
                                 inTimeStamp,
                                 state->connection.sourceOutputNumber,
                                 inNumberFrames,
                                 ioData);
    }

    if (status != noErr) {
        atomic_store(&state->lastError, status);
        SKBPRecordRender(state, inNumberFrames, SKBPNowNanos() - start);
        return status;
    }

    SKBPAnalyzeAudio(state, ioData, inNumberFrames);
    SKBPRecordRender(state, inNumberFrames, SKBPNowNanos() - start);
    atomic_store(&state->lastError, noErr);
    (void)inOutputBusNumber;
    return noErr;
}

OSStatus SKBPProcess(void *self, AudioUnitRenderActionFlags *ioActionFlags,
                            const AudioTimeStamp *inTimeStamp, UInt32 inNumberFrames,
                            AudioBufferList *ioData)
{
    (void)ioActionFlags;
    (void)inTimeStamp;
    SKBPState *state = SKBPStateFromSelf(self);
    if (!state) {
        return kAudioUnitErr_Uninitialized;
    }
    uint64_t start = SKBPNowNanos();
    SKBPAnalyzeAudio(state, ioData, inNumberFrames);
    SKBPRecordRender(state, inNumberFrames, SKBPNowNanos() - start);
    atomic_store(&state->lastError, noErr);
    return noErr;
}

OSStatus SKBPProcessMultiple(void *self, AudioUnitRenderActionFlags *ioActionFlags,
                                    const AudioTimeStamp *inTimeStamp, UInt32 inNumberFrames,
                                    UInt32 inNumberInputBufferLists,
                                    const AudioBufferList *const *inInputBufferLists,
                                    UInt32 inNumberOutputBufferLists,
                                    AudioBufferList *const *ioOutputBufferLists)
{
    (void)ioActionFlags;
    (void)inTimeStamp;
    SKBPState *state = SKBPStateFromSelf(self);
    if (!state) {
        return kAudioUnitErr_Uninitialized;
    }

    uint64_t start = SKBPNowNanos();
    const AudioBufferList *input = inNumberInputBufferLists > 0 ? inInputBufferLists[0] : NULL;
    AudioBufferList *firstOutput = NULL;
    for (UInt32 index = 0; index < inNumberOutputBufferLists; index++) {
        AudioBufferList *output = ioOutputBufferLists[index];
        if (!firstOutput) {
            firstOutput = output;
        }
        SKBPCopyAudioBufferList(output, input);
    }
    SKBPAnalyzeAudio(state, firstOutput, inNumberFrames);
    SKBPRecordRender(state, inNumberFrames, SKBPNowNanos() - start);
    atomic_store(&state->lastError, noErr);
    return noErr;
}
