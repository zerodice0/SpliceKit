//
//  SpliceKitLiveCamAudio.m
//  Derives writer audio settings from the capture format, tracks discontinuities, meters PCM samples, and appends audio.
//

#import "SpliceKitLiveCamInternal.h"

@implementation SpliceKitLiveCamPanel (Audio)

- (NSDictionary<NSString *, id> *)audioWriterSettingsForCurrentSession {
    // Apple's recommendation is derived from the configured capture session,
    // so it retains a mono USB microphone as mono and uses its actual sample
    // rate. The previous fixed 48 kHz/stereo dictionary made AVAssetWriter
    // perform an undocumented real-time mono-to-stereo conversion for the
    // Shure MVX2U, which is both unnecessary and vulnerable to crackle when
    // the 4K video path is under pressure.
    NSDictionary<NSString *, id> *recommended =
        [self.audioOutput recommendedAudioSettingsForAssetWriterWithOutputFileType:AVFileTypeQuickTimeMovie];
    NSNumber *recommendedRate = recommended[AVSampleRateKey];
    NSNumber *recommendedChannels = recommended[AVNumberOfChannelsKey];
    if (recommended.count > 0 && recommendedRate.doubleValue > 0.0 &&
        recommendedChannels.unsignedIntegerValue > 0) {
        return recommended;
    }

    // The recommendation should be available once the session is running, but
    // retain a format-aware fallback for devices/drivers that do not provide
    // one. Read the active audio ASBD instead of assuming every microphone is
    // stereo.
    double sampleRate = 48000.0;
    NSUInteger channelCount = 1;
    AVCaptureDevice *audioDevice = self.audioInput.device;
    CMFormatDescriptionRef formatDescription = audioDevice.activeFormat.formatDescription;
    if (formatDescription &&
        CMFormatDescriptionGetMediaType(formatDescription) == kCMMediaType_Audio) {
        const AudioStreamBasicDescription *asbd =
            CMAudioFormatDescriptionGetStreamBasicDescription(formatDescription);
        if (asbd) {
            if (asbd->mSampleRate > 0.0) sampleRate = asbd->mSampleRate;
            if (asbd->mChannelsPerFrame > 0) {
                channelCount = MIN((NSUInteger)2, (NSUInteger)asbd->mChannelsPerFrame);
            }
        }
    }

    return @{
        AVFormatIDKey: @(kAudioFormatMPEG4AAC),
        AVNumberOfChannelsKey: @(channelCount),
        AVSampleRateKey: @(sampleRate),
        AVEncoderBitRateKey: @(channelCount == 1 ? 96000 : 160000),
        AVEncoderAudioQualityKey: @(AVAudioQualityHigh),
    };
}

- (void)trackAudioFormatAndContinuityFromSampleBuffer:(CMSampleBufferRef)sampleBuffer {
    CMFormatDescriptionRef format = CMSampleBufferGetFormatDescription(sampleBuffer);
    const AudioStreamBasicDescription *asbd =
        CMAudioFormatDescriptionGetStreamBasicDescription(format);
    if (!asbd) return;

    double sampleRate = asbd->mSampleRate;
    NSUInteger channels = asbd->mChannelsPerFrame;
    BOOL formatChanged = !self.audioFormatLogged ||
        fabs(self.capturedAudioSampleRate - sampleRate) > 0.5 ||
        self.capturedAudioChannels != channels;
    self.capturedAudioSampleRate = sampleRate;
    self.capturedAudioChannels = channels;
    if (formatChanged) {
        self.audioFormatLogged = YES;
        SpliceKit_log(@"[LiveCamAudio] source format rate=%.0fHz channels=%lu format=0x%08x flags=0x%08x bits=%u bytesPerFrame=%u",
                      sampleRate,
                      (unsigned long)channels,
                      (unsigned int)asbd->mFormatID,
                      (unsigned int)asbd->mFormatFlags,
                      (unsigned int)asbd->mBitsPerChannel,
                      (unsigned int)asbd->mBytesPerFrame);
    }

    CMTime pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer);
    CMItemCount sampleCount = CMSampleBufferGetNumSamples(sampleBuffer);
    if (!CMTIME_IS_VALID(pts) || sampleRate <= 0.0 || sampleCount <= 0) {
        self.expectedNextAudioPTS = kCMTimeInvalid;
        return;
    }

    if (self.recordingActive && CMTIME_IS_VALID(self.expectedNextAudioPTS)) {
        double gapSeconds = CMTimeGetSeconds(CMTimeSubtract(pts, self.expectedNextAudioPTS));
        // Host-time conversion can introduce sub-millisecond rounding. A gap
        // beyond 2 ms is large enough to be audible and indicates a capture
        // discontinuity, even when AVAssetWriter itself reports zero drops.
        if (isfinite(gapSeconds) && fabs(gapSeconds) > 0.002) {
            self.sourceAudioDiscontinuities += 1;
            self.sourceAudioGapFrames += (NSUInteger)llround(fabs(gapSeconds) * sampleRate);
            NSUInteger eventCount = self.sourceAudioDiscontinuities;
            if (eventCount <= 8 || eventCount % 25 == 0) {
                SpliceKit_log(@"[LiveCamAudio] source discontinuity #%lu gap=%+.3fms near %.3fs",
                              (unsigned long)eventCount,
                              gapSeconds * 1000.0,
                              CMTimeGetSeconds(pts));
            }
        }
    }

    CMTime bufferDuration = CMTimeMakeWithSeconds((double)sampleCount / sampleRate, 1000000000);
    self.expectedNextAudioPTS = CMTimeAdd(pts, bufferDuration);
}

- (void)handleAudioMeterFromSampleBuffer:(CMSampleBufferRef)sampleBuffer {
    self.audioMeterBuffersReceived += 1;

    // Metering is intentionally capped at 20 Hz. Do this before inspecting or
    // copying the PCM payload so the audio callback stays lightweight even for
    // high-rate/multichannel devices.
    NSTimeInterval now = CACurrentMediaTime();
    if (now - self.lastAudioMeterDispatchTime < 0.05) return;
    self.lastAudioMeterDispatchTime = now;

    CMFormatDescriptionRef format = CMSampleBufferGetFormatDescription(sampleBuffer);
    const AudioStreamBasicDescription *asbd =
        CMAudioFormatDescriptionGetStreamBasicDescription(format);
    if (!asbd) return;

    // Ask Core Media for the exact AudioBufferList size first. AVCapture can
    // return more buffers than the old fixed stack-sized estimate (especially
    // for non-interleaved and aggregate devices), in which case the previous
    // code returned kCMSampleBufferError_ArrayTooSmall and silently left the
    // UI frozen. The first call is a size query and does not copy audio.
    size_t bufferListSize = 0;
    OSStatus status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
        sampleBuffer,
        &bufferListSize,
        NULL,
        0,
        NULL,
        NULL,
        0,
        NULL);
    if (status != noErr || bufferListSize < sizeof(AudioBufferList)) {
        self.audioMeterLastError = status != noErr ? status : kCMSampleBufferError_ArrayTooSmall;
        return;
    }

    AudioBufferList *audioBufferList = calloc(1, bufferListSize);
    if (!audioBufferList) return;

    CMBlockBufferRef blockBuffer = NULL;
    status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
        sampleBuffer,
        NULL,
        audioBufferList,
        bufferListSize,
        NULL,
        NULL,
        kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
        &blockBuffer);

    if (status != noErr) {
        self.audioMeterLastError = status;
        free(audioBufferList);
        if (blockBuffer) CFRelease(blockBuffer);
        return;
    }

    double total = 0.0;
    double peak = 0.0;
    NSUInteger count = 0;
    for (UInt32 i = 0; i < audioBufferList->mNumberBuffers; i++) {
        AudioBuffer buffer = audioBufferList->mBuffers[i];
        if (!buffer.mData || buffer.mDataByteSize == 0) continue;

        BOOL isFloat = (asbd->mFormatFlags & kAudioFormatFlagIsFloat) != 0;
        BOOL isSignedInteger = (asbd->mFormatFlags & kAudioFormatFlagIsSignedInteger) != 0;
        if (isFloat && asbd->mBitsPerChannel == 32) {
            const float *samples = (const float *)buffer.mData;
            NSUInteger sampleCount = buffer.mDataByteSize / sizeof(float);
            for (NSUInteger s = 0; s < sampleCount; s++) {
                double value = samples[s];
                total += value * value;
                peak = MAX(peak, fabs(value));
            }
            count += sampleCount;
        } else if (isFloat && asbd->mBitsPerChannel == 64) {
            const double *samples = (const double *)buffer.mData;
            NSUInteger sampleCount = buffer.mDataByteSize / sizeof(double);
            for (NSUInteger s = 0; s < sampleCount; s++) {
                double value = samples[s];
                total += value * value;
                peak = MAX(peak, fabs(value));
            }
            count += sampleCount;
        } else if (isSignedInteger && asbd->mBitsPerChannel == 16) {
            const int16_t *samples = (const int16_t *)buffer.mData;
            NSUInteger sampleCount = buffer.mDataByteSize / sizeof(int16_t);
            for (NSUInteger s = 0; s < sampleCount; s++) {
                double normalized = (double)samples[s] / 32768.0;
                total += normalized * normalized;
                peak = MAX(peak, fabs(normalized));
            }
            count += sampleCount;
        } else if (isSignedInteger && asbd->mBitsPerChannel == 24) {
            BOOL nonInterleaved =
                (asbd->mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0;
            BOOL bigEndian =
                (asbd->mFormatFlags & kAudioFormatFlagIsBigEndian) != 0;
            BOOL alignedHigh =
                (asbd->mFormatFlags & kAudioFormatFlagIsAlignedHigh) != 0;
            UInt32 bytesPerSample = nonInterleaved
                ? asbd->mBytesPerFrame
                : (asbd->mChannelsPerFrame > 0
                    ? asbd->mBytesPerFrame / asbd->mChannelsPerFrame
                    : 0);

            if (bytesPerSample == 4) {
                const int32_t *samples = (const int32_t *)buffer.mData;
                NSUInteger sampleCount = buffer.mDataByteSize / sizeof(int32_t);
                for (NSUInteger s = 0; s < sampleCount; s++) {
                    int32_t value = samples[s];
                    if (bigEndian) value = (int32_t)CFSwapInt32BigToHost((uint32_t)value);
                    if (!alignedHigh) value = (int32_t)((uint32_t)value << 8);
                    double normalized = (double)value / 2147483648.0;
                    total += normalized * normalized;
                    peak = MAX(peak, fabs(normalized));
                }
                count += sampleCount;
            } else if (bytesPerSample == 3) {
                const uint8_t *bytes = (const uint8_t *)buffer.mData;
                NSUInteger sampleCount = buffer.mDataByteSize / 3;
                for (NSUInteger s = 0; s < sampleCount; s++) {
                    const uint8_t *sample = bytes + s * 3;
                    int32_t value = bigEndian
                        ? ((int32_t)sample[0] << 16) | ((int32_t)sample[1] << 8) | sample[2]
                        : ((int32_t)sample[2] << 16) | ((int32_t)sample[1] << 8) | sample[0];
                    if (value & 0x00800000) value |= (int32_t)0xff000000;
                    double normalized = (double)value / 8388608.0;
                    total += normalized * normalized;
                    peak = MAX(peak, fabs(normalized));
                }
                count += sampleCount;
            }
        } else if (isSignedInteger && asbd->mBitsPerChannel == 32) {
            const int32_t *samples = (const int32_t *)buffer.mData;
            NSUInteger sampleCount = buffer.mDataByteSize / sizeof(int32_t);
            for (NSUInteger s = 0; s < sampleCount; s++) {
                double normalized = (double)samples[s] / 2147483648.0;
                total += normalized * normalized;
                peak = MAX(peak, fabs(normalized));
            }
            count += sampleCount;
        }
    }

    if (blockBuffer) CFRelease(blockBuffer);
    free(audioBufferList);

    self.audioMeterDecodedSamples = count;
    if (count == 0) {
        self.audioMeterLastError = kCMSampleBufferError_InvalidMediaFormat;
        return;
    }
    self.audioMeterLastError = noErr;

    double rms = sqrt(total / (double)count);
    self.smoothedAudioLevel = (self.smoothedAudioLevel * 0.82) + (rms * 0.18);
    double rmsDB = self.smoothedAudioLevel > 0.000001
        ? 20.0 * log10(self.smoothedAudioLevel)
        : -60.0;
    double peakDB = peak > 0.000001 ? 20.0 * log10(peak) : -60.0;

    dispatch_async(dispatch_get_main_queue(), ^{
        [self.audioMeter updateWithRMSDB:rmsDB peakDB:peakDB];
    });
}

- (void)appendAudioSampleBuffer:(CMSampleBufferRef)sampleBuffer {
    AVAssetWriterInput *input = self.audioWriterInput;
    CMTime startTime = self.audioWriterStartTime;
    if (!self.recordingActive || !input || !CMTIME_IS_NUMERIC(startTime) || self.writerFailure) return;
    CMTime pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer);
    if (!CMTIME_IS_NUMERIC(pts) || CMTIME_COMPARE_INLINE(pts, <, startTime)) return;

    AVAssetWriter *writer = self.assetWriter;
    @try {
        if (writer.status != AVAssetWriterStatusWriting) {
            [self reportRecordingFailure:writer.error.localizedDescription ?: @"The writer stopped accepting audio."];
            return;
        }
        if (!input.readyForMoreMediaData) {
            self.droppedAudioFrames++;
            return;
        }
        if (![input appendSampleBuffer:sampleBuffer]) {
            self.droppedAudioFrames++;
            if (writer.status != AVAssetWriterStatusWriting) {
                [self reportRecordingFailure:writer.error.localizedDescription ?: @"Could not append audio."];
            }
        }
    } @catch (NSException *exception) {
        [self reportRecordingFailure:writer.error.localizedDescription ?: exception.reason];
    }
}

@end
