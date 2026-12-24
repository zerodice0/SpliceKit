//
//  SpliceKitAudioBusProbeMetrics.c
//  Manages render buffers, measures audio and render timing, and writes the probe status files.
//

#include "SpliceKitAudioBusProbeInternal.h"

uint64_t SKBPNowNanos(void)
{
    return clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
}

void SKBPResetStats(SKBPState *state)
{
    atomic_store(&state->renderCount, 0);
    atomic_store(&state->nonSilentRenderCount, 0);
    atomic_store(&state->silentRenderCount, 0);
    atomic_store(&state->totalFrames, 0);
    atomic_store(&state->maxFrames, 0);
    atomic_store(&state->lastFrames, 0);
    atomic_store(&state->totalRenderNanos, 0);
    atomic_store(&state->lastRenderNanos, 0);
    atomic_store(&state->maxRenderNanos, 0);
    atomic_store(&state->lastRenderAtNanos, 0);
    atomic_store(&state->lastChannels, 0);
    atomic_store(&state->lastError, noErr);
    atomic_store(&state->lastPeak, 0.0);
    atomic_store(&state->lastRMS, 0.0);
}

double SKBPParameterValue(SKBPState *state, AudioUnitParameterID inID)
{
    uint64_t now = SKBPNowNanos();
    uint64_t count = atomic_load(&state->renderCount);
    uint64_t totalRender = atomic_load(&state->totalRenderNanos);
    uint64_t maxRender = atomic_load(&state->maxRenderNanos);
    uint64_t lastAt = atomic_load(&state->lastRenderAtNanos);
    uint64_t lastFrames = atomic_load(&state->lastFrames);
    double peak = atomic_load(&state->lastPeak);
    double sampleRate = atomic_load(&state->sampleRate);

    switch (inID) {
        case kSKBPParamReceivingAudio:
            return (lastAt != 0 && now - lastAt <= SKBP_RECEIVE_WINDOW_NS && peak > SKBP_AUDIO_THRESHOLD) ? 1.0 : 0.0;
        case kSKBPParamInputPeak:
            return peak;
        case kSKBPParamInputRMS:
            return atomic_load(&state->lastRMS);
        case kSKBPParamAverageRenderMs:
            return count == 0 ? 0.0 : ((double)totalRender / (double)count) / 1000000.0;
        case kSKBPParamMaxRenderMs:
            return (double)maxRender / 1000000.0;
        case kSKBPParamCPULoad: {
            double avgSeconds = count == 0 ? 0.0 : ((double)totalRender / (double)count) / 1000000000.0;
            double bufferSeconds = sampleRate > 0.0 && lastFrames > 0 ? (double)lastFrames / sampleRate : 0.0;
            return bufferSeconds > 0.0 ? fmin(avgSeconds / bufferSeconds, 1.0) : 0.0;
        }
        case kSKBPParamLastRenderAgeMs:
            return lastAt == 0 ? -1.0 : (double)(now - lastAt) / 1000000.0;
        case kSKBPParamRenderCount:
            return (double)count;
        case kSKBPParamLastFrames:
            return (double)lastFrames;
        case kSKBPParamResetStats:
            return 0.0;
        default:
            return 0.0;
    }
}

static void SKBPUpdateMax(atomic_uint_fast64_t *slot, uint64_t value)
{
    uint64_t current = atomic_load(slot);
    while (value > current && !atomic_compare_exchange_weak(slot, &current, value)) {
    }
}

static void SKBPZeroAudio(AudioBufferList *ioData)
{
    if (!ioData) {
        return;
    }
    for (UInt32 index = 0; index < ioData->mNumberBuffers; index++) {
        AudioBuffer *buffer = &ioData->mBuffers[index];
        if (buffer->mData && buffer->mDataByteSize > 0) {
            memset(buffer->mData, 0, buffer->mDataByteSize);
        }
    }
}

OSStatus SKBPEnsureWritableBuffers(SKBPState *state, AudioBufferList *ioData, UInt32 inNumberFrames)
{
    if (!ioData) {
        return noErr;
    }
    if (ioData->mNumberBuffers > SKBP_MAX_SCRATCH_BUFFERS) {
        return kAudioUnitErr_TooManyFramesToProcess;
    }

    bool nonInterleaved = (state->outputFormat.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0;
    UInt32 bytesPerFrame = state->outputFormat.mBytesPerFrame > 0 ? state->outputFormat.mBytesPerFrame : sizeof(float);
    UInt32 defaultChannels = nonInterleaved ? 1 : state->outputFormat.mChannelsPerFrame;
    if (defaultChannels == 0) {
        defaultChannels = 1;
    }

    for (UInt32 index = 0; index < ioData->mNumberBuffers; index++) {
        AudioBuffer *buffer = &ioData->mBuffers[index];
        UInt32 channels = buffer->mNumberChannels > 0 ? buffer->mNumberChannels : defaultChannels;
        UInt32 requiredBytes = buffer->mDataByteSize;
        if (requiredBytes == 0) {
            requiredBytes = inNumberFrames * bytesPerFrame * channels;
            buffer->mDataByteSize = requiredBytes;
        }
        if (buffer->mNumberChannels == 0) {
            buffer->mNumberChannels = channels;
        }
        if (!buffer->mData && requiredBytes > 0) {
            if (state->scratchBufferSizes[index] < requiredBytes) {
                void *newBuffer = realloc(state->scratchBuffers[index], requiredBytes);
                if (!newBuffer) {
                    return kAudioUnitErr_FailedInitialization;
                }
                state->scratchBuffers[index] = newBuffer;
                state->scratchBufferSizes[index] = requiredBytes;
            }
            buffer->mData = state->scratchBuffers[index];
        }
    }
    return noErr;
}

static bool SKBPHasNonzeroBytes(const void *data, UInt32 byteCount)
{
    const uint8_t *bytes = (const uint8_t *)data;
    for (UInt32 index = 0; index < byteCount; index++) {
        if (bytes[index] != 0) {
            return true;
        }
    }
    return false;
}

void SKBPAnalyzeAudio(SKBPState *state, AudioBufferList *ioData, UInt32 inNumberFrames)
{
    double peak = 0.0;
    double squareSum = 0.0;
    uint64_t sampleCount = 0;
    UInt32 channelCount = 0;
    bool unknownNonzero = false;
    AudioStreamBasicDescription format = state->outputFormat;
    UInt32 bytesPerSample = format.mBitsPerChannel > 0 ? format.mBitsPerChannel / 8 : sizeof(float);
    bool isLinearPCM = format.mFormatID == kAudioFormatLinearPCM || format.mFormatID == 0;
    bool isFloat = (format.mFormatFlags & kAudioFormatFlagIsFloat) != 0;
    bool isSignedInteger = (format.mFormatFlags & kAudioFormatFlagIsSignedInteger) != 0;

    if (!ioData) {
        atomic_store(&state->lastPeak, 0.0);
        atomic_store(&state->lastRMS, 0.0);
        return;
    }

    for (UInt32 bufferIndex = 0; bufferIndex < ioData->mNumberBuffers; bufferIndex++) {
        AudioBuffer *buffer = &ioData->mBuffers[bufferIndex];
        if (!buffer->mData || buffer->mDataByteSize == 0) {
            continue;
        }

        UInt32 bufferChannels = buffer->mNumberChannels;
        if (bufferChannels == 0) {
            bufferChannels = format.mChannelsPerFrame > 0 ? format.mChannelsPerFrame : 1;
        }
        channelCount += bufferChannels;

        if (!isLinearPCM || bytesPerSample == 0) {
            unknownNonzero = unknownNonzero || SKBPHasNonzeroBytes(buffer->mData, buffer->mDataByteSize);
            continue;
        }

        uint64_t availableSamples = buffer->mDataByteSize / bytesPerSample;
        uint64_t expectedSamples = (uint64_t)inNumberFrames * (uint64_t)bufferChannels;
        uint64_t samples = expectedSamples > 0 && expectedSamples < availableSamples ? expectedSamples : availableSamples;

        if (isFloat && bytesPerSample == sizeof(float)) {
            const float *values = (const float *)buffer->mData;
            for (uint64_t index = 0; index < samples; index++) {
                double value = fabs((double)values[index]);
                peak = fmax(peak, value);
                squareSum += value * value;
            }
            sampleCount += samples;
        } else if (isFloat && bytesPerSample == sizeof(double)) {
            const double *values = (const double *)buffer->mData;
            for (uint64_t index = 0; index < samples; index++) {
                double value = fabs(values[index]);
                peak = fmax(peak, value);
                squareSum += value * value;
            }
            sampleCount += samples;
        } else if (isSignedInteger && bytesPerSample == sizeof(int16_t)) {
            const int16_t *values = (const int16_t *)buffer->mData;
            for (uint64_t index = 0; index < samples; index++) {
                double value = fabs((double)values[index] / 32768.0);
                peak = fmax(peak, value);
                squareSum += value * value;
            }
            sampleCount += samples;
        } else if (isSignedInteger && bytesPerSample == sizeof(int32_t)) {
            const int32_t *values = (const int32_t *)buffer->mData;
            for (uint64_t index = 0; index < samples; index++) {
                double value = fabs((double)values[index] / 2147483648.0);
                peak = fmax(peak, value);
                squareSum += value * value;
            }
            sampleCount += samples;
        } else {
            unknownNonzero = unknownNonzero || SKBPHasNonzeroBytes(buffer->mData, buffer->mDataByteSize);
        }
    }

    if (sampleCount == 0 && unknownNonzero) {
        peak = 1.0;
        squareSum = 1.0;
        sampleCount = 1;
    }

    double rms = sampleCount == 0 ? 0.0 : sqrt(squareSum / (double)sampleCount);
    atomic_store(&state->lastPeak, peak);
    atomic_store(&state->lastRMS, rms);
    atomic_store(&state->lastChannels, channelCount);
    if (peak > SKBP_AUDIO_THRESHOLD || rms > SKBP_AUDIO_THRESHOLD) {
        atomic_fetch_add(&state->nonSilentRenderCount, 1);
    } else {
        atomic_fetch_add(&state->silentRenderCount, 1);
    }
}

void SKBPRecordRender(SKBPState *state, UInt32 inNumberFrames, uint64_t renderNanos)
{
    atomic_fetch_add(&state->renderCount, 1);
    atomic_fetch_add(&state->totalFrames, inNumberFrames);
    atomic_fetch_add(&state->totalRenderNanos, renderNanos);
    atomic_store(&state->lastFrames, inNumberFrames);
    atomic_store(&state->lastRenderNanos, renderNanos);
    atomic_store(&state->lastRenderAtNanos, SKBPNowNanos());
    SKBPUpdateMax(&state->maxFrames, inNumberFrames);
    SKBPUpdateMax(&state->maxRenderNanos, renderNanos);
}

static void SKBPWriteStatusPayload(SKBPState *state, FILE *file)
{
    uint64_t now = SKBPNowNanos();
    uint64_t count = atomic_load(&state->renderCount);
    uint64_t nonSilent = atomic_load(&state->nonSilentRenderCount);
    uint64_t silent = atomic_load(&state->silentRenderCount);
    uint64_t lastAt = atomic_load(&state->lastRenderAtNanos);
    double receive = SKBPParameterValue(state, kSKBPParamReceivingAudio);
    double avgMs = SKBPParameterValue(state, kSKBPParamAverageRenderMs);
    double cpuLoad = SKBPParameterValue(state, kSKBPParamCPULoad);
    double ageMs = lastAt == 0 ? -1.0 : (double)(now - lastAt) / 1000000.0;

    fprintf(file,
            "{\n"
            "  \"plugin\": \"%s\",\n"
            "  \"pid\": %d,\n"
            "  \"instance\": \"%p\",\n"
            "  \"receivingAudio\": %s,\n"
            "  \"renderCount\": %llu,\n"
            "  \"nonSilentRenderCount\": %llu,\n"
            "  \"silentRenderCount\": %llu,\n"
            "  \"lastRenderAgeMs\": %.3f,\n"
            "  \"lastFrames\": %llu,\n"
            "  \"maxFrames\": %llu,\n"
            "  \"channels\": %u,\n"
            "  \"sampleRate\": %.1f,\n"
            "  \"peak\": %.8f,\n"
            "  \"rms\": %.8f,\n"
            "  \"avgRenderMs\": %.6f,\n"
            "  \"lastRenderMs\": %.6f,\n"
            "  \"maxRenderMs\": %.6f,\n"
            "  \"cpuLoad\": %.8f,\n"
            "  \"lastError\": %d,\n"
            "  \"metricsPath\": \"%s\"\n"
            "}\n",
            SKBP_PLUGIN_NAME,
            getpid(),
            (void *)state,
            receive > 0.5 ? "true" : "false",
            (unsigned long long)count,
            (unsigned long long)nonSilent,
            (unsigned long long)silent,
            ageMs,
            (unsigned long long)atomic_load(&state->lastFrames),
            (unsigned long long)atomic_load(&state->maxFrames),
            (unsigned int)atomic_load(&state->lastChannels),
            atomic_load(&state->sampleRate),
            atomic_load(&state->lastPeak),
            atomic_load(&state->lastRMS),
            avgMs,
            (double)atomic_load(&state->lastRenderNanos) / 1000000.0,
            (double)atomic_load(&state->maxRenderNanos) / 1000000.0,
            cpuLoad,
            atomic_load(&state->lastError),
            state->metricsPath);
}

void SKBPWriteStatus(SKBPState *state)
{
    char tempPath[PATH_MAX];
    snprintf(tempPath, sizeof(tempPath), "%s.tmp", state->metricsPath);

    FILE *file = fopen(tempPath, "w");
    if (!file) {
        return;
    }
    SKBPWriteStatusPayload(state, file);
    fclose(file);

    rename(tempPath, state->metricsPath);

    char latestTempPath[PATH_MAX];
    snprintf(latestTempPath, sizeof(latestTempPath), "%s.tmp", state->latestPath);
    FILE *latest = fopen(latestTempPath, "w");
    if (latest) {
        SKBPWriteStatusPayload(state, latest);
        fclose(latest);
        rename(latestTempPath, state->latestPath);
    }
    unlink(tempPath);
    unlink(latestTempPath);
}

void *SKBPWriterMain(void *context)
{
    SKBPState *state = (SKBPState *)context;
    while (!atomic_load(&state->stopWriter)) {
        SKBPWriteStatus(state);
        usleep(250000);
    }
    SKBPWriteStatus(state);
    return NULL;
}

void SKBPCopyAudioBufferList(AudioBufferList *output, const AudioBufferList *input)
{
    if (!output) {
        return;
    }
    if (!input) {
        SKBPZeroAudio(output);
        return;
    }
    UInt32 count = output->mNumberBuffers < input->mNumberBuffers ? output->mNumberBuffers : input->mNumberBuffers;
    for (UInt32 index = 0; index < count; index++) {
        AudioBuffer *outBuffer = &output->mBuffers[index];
        const AudioBuffer *inBuffer = &input->mBuffers[index];
        UInt32 bytesToCopy = outBuffer->mDataByteSize < inBuffer->mDataByteSize ?
                             outBuffer->mDataByteSize : inBuffer->mDataByteSize;
        if (outBuffer->mData && inBuffer->mData && bytesToCopy > 0) {
            memcpy(outBuffer->mData, inBuffer->mData, bytesToCopy);
            if (outBuffer->mDataByteSize > bytesToCopy) {
                memset((uint8_t *)outBuffer->mData + bytesToCopy, 0, outBuffer->mDataByteSize - bytesToCopy);
            }
        }
    }
    for (UInt32 index = count; index < output->mNumberBuffers; index++) {
        AudioBuffer *outBuffer = &output->mBuffers[index];
        if (outBuffer->mData && outBuffer->mDataByteSize > 0) {
            memset(outBuffer->mData, 0, outBuffer->mDataByteSize);
        }
    }
}
