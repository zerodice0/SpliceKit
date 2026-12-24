//
//  SpliceKitURLImportNormalization.m
//  Inspects media and normalizes it through stream copy or transcoding before import.
//

#import "SpliceKitURLImportInternal.h"

static NSString *SpliceKitURLImportCMTimeString(CMTime time, NSString *fallback) {
    if (CMTIME_IS_VALID(time) && !CMTIME_IS_INDEFINITE(time) && time.timescale > 0 && time.value >= 0) {
        return [NSString stringWithFormat:@"%lld/%ds", time.value, time.timescale];
    }
    return fallback ?: @"2400/2400s";
}

static FourCharCode SpliceKitURLImportTrackCodecType(AVAssetTrack *track) {
    if (!track) return 0;
    NSArray *formatDescriptions = track.formatDescriptions;
    id firstDescription = formatDescriptions.firstObject;
    if (!firstDescription) return 0;
    return CMFormatDescriptionGetMediaSubType((CMFormatDescriptionRef)firstDescription);
}

static FourCharCode SpliceKitURLImportVideoCodecType(AVAssetTrack *videoTrack) {
    return SpliceKitURLImportTrackCodecType(videoTrack);
}

static FourCharCode SpliceKitURLImportAudioCodecType(AVAssetTrack *audioTrack) {
    return SpliceKitURLImportTrackCodecType(audioTrack);
}

static NSString *SpliceKitURLImportFourCCString(FourCharCode code) {
    if (code == 0) return @"";
    char chars[5] = {
        (char)((code >> 24) & 0xFF),
        (char)((code >> 16) & 0xFF),
        (char)((code >> 8) & 0xFF),
        (char)(code & 0xFF),
        0
    };
    return [NSString stringWithUTF8String:chars] ?: @"";
}

static BOOL SpliceKitURLImportCanonicalFrameTimingForRate(double fps,
                                                          int *outTimescale,
                                                          int *outFrameTicks) {
    if (!(fps > 0.0) || !isfinite(fps)) return NO;

    struct {
        double fps;
        int timescale;
        int frameTicks;
    } knownRates[] = {
        { 24000.0 / 1001.0, 24000, 1001 },
        { 24.0,             24000, 1000 },
        { 25.0,             25000, 1000 },
        { 30000.0 / 1001.0, 30000, 1001 },
        { 30.0,             30000, 1000 },
        { 50.0,             50000, 1000 },
        { 60000.0 / 1001.0, 60000, 1001 },
        { 60.0,             60000, 1000 },
    };

    for (size_t i = 0; i < sizeof(knownRates) / sizeof(knownRates[0]); ++i) {
        if (fabs(fps - knownRates[i].fps) <= 0.05) {
            if (outTimescale) *outTimescale = knownRates[i].timescale;
            if (outFrameTicks) *outFrameTicks = knownRates[i].frameTicks;
            return YES;
        }
    }

    int timescale = (int)lrint(fps * 1000.0);
    if (timescale <= 0) return NO;
    if (outTimescale) *outTimescale = timescale;
    if (outFrameTicks) *outFrameTicks = 1000;
    return YES;
}

static BOOL SpliceKitURLImportCanonicalFrameTimingForTrack(AVAssetTrack *videoTrack,
                                                           int *outTimescale,
                                                           int *outFrameTicks) {
    if (!videoTrack) return NO;
    if (SpliceKitURLImportCanonicalFrameTimingForRate(videoTrack.nominalFrameRate,
                                                      outTimescale,
                                                      outFrameTicks)) {
        return YES;
    }

    CMTime minFrameDuration = videoTrack.minFrameDuration;
    if (CMTIME_IS_VALID(minFrameDuration) && !CMTIME_IS_INDEFINITE(minFrameDuration) &&
        minFrameDuration.value > 0 && minFrameDuration.timescale > 0) {
        double fps = (double)minFrameDuration.timescale / (double)minFrameDuration.value;
        return SpliceKitURLImportCanonicalFrameTimingForRate(fps, outTimescale, outFrameTicks);
    }
    return NO;
}

static BOOL SpliceKitURLImportCMTimeMatchesRational(CMTime time, int value, int timescale) {
    if (!CMTIME_IS_VALID(time) || CMTIME_IS_INDEFINITE(time) ||
        time.value <= 0 || time.timescale <= 0 ||
        value <= 0 || timescale <= 0) {
        return NO;
    }
    return (int64_t)time.value * (int64_t)timescale == (int64_t)value * (int64_t)time.timescale;
}

BOOL SpliceKitURLImportNormalizationModeUsesStreamCopy(NSString *mode) {
    NSString *normalized = SpliceKitURLImportTrimmedString(mode);
    return [normalized isEqualToString:@"rewrite_timestamps"] ||
           [normalized isEqualToString:@"remux_copy"] ||
           [normalized isEqualToString:@"remux_copy_rewrite_timestamps"];
}

BOOL SpliceKitURLImportNormalizationModeNeedsTimestampRewrite(NSString *mode) {
    NSString *normalized = SpliceKitURLImportTrimmedString(mode);
    return [normalized isEqualToString:@"rewrite_timestamps"] ||
           [normalized isEqualToString:@"remux_copy_rewrite_timestamps"];
}

NSString *SpliceKitURLImportOutputExtensionForNormalizationMode(NSString *mode) {
    NSString *normalized = SpliceKitURLImportTrimmedString(mode);
    if ([normalized isEqualToString:@"rewrite_timestamps"] ||
        [normalized isEqualToString:@"remux_copy"] ||
        [normalized isEqualToString:@"remux_copy_rewrite_timestamps"]) {
        return @"mp4";
    }
    return @"mov";
}

// Video codecs we can stream-copy from MKV/WebM into an MP4 container without
// re-encoding. AVFoundation and Final Cut play these natively (VP9/VP8 via the
// SpliceKit VP9 decoder bundle; h264/hevc/av1/mpeg4/prores via the system).
static BOOL SpliceKitURLImportVideoCodecCanStreamCopyToMP4(NSString *codecName) {
    NSString *normalized = SpliceKitURLImportTrimmedString(codecName).lowercaseString;
    if (normalized.length == 0) return NO;
    return [normalized isEqualToString:@"vp9"] ||
           [normalized isEqualToString:@"vp8"] ||
           [normalized isEqualToString:@"h264"] ||
           [normalized isEqualToString:@"avc"] ||
           [normalized isEqualToString:@"avc1"] ||
           [normalized isEqualToString:@"hevc"] ||
           [normalized isEqualToString:@"h265"] ||
           [normalized isEqualToString:@"av1"] ||
           [normalized isEqualToString:@"mpeg4"] ||
           [normalized isEqualToString:@"mpeg2video"] ||
           [normalized isEqualToString:@"prores"];
}

// Audio codecs we can stream-copy into an MP4 container. Everything else is
// re-encoded to AAC 192k during the remux so the shadow MP4 is guaranteed to
// be playable in Final Cut.
static BOOL SpliceKitURLImportAudioCodecCanStreamCopyToMP4(NSString *codecName) {
    NSString *normalized = SpliceKitURLImportTrimmedString(codecName).lowercaseString;
    if (normalized.length == 0) return NO;
    if ([normalized containsString:@"aac"]) return YES;
    return [normalized isEqualToString:@"mp3"] ||
           [normalized isEqualToString:@"ac3"] ||
           [normalized isEqualToString:@"eac3"] ||
           [normalized isEqualToString:@"alac"] ||
           [normalized isEqualToString:@"mp4a"] ||
           [normalized hasPrefix:@"pcm"];
}

// True when the video codec in an MKV/WebM benefits from CFR timestamp rewriting
// during stream-copy to MP4. Every codec we stream-copy suffers the same MKV
// millisecond-quantization problem — avg deltas of 42/41/42ms land as an ugly
// 1/16000 MP4 time_base instead of the canonical 1/24000 (or 1/30000, etc.).
// The setts bitstream filter rewrites packet PTS/DTS to a clean CFR grid using
// a B-frame-safe expression (see the ffmpeg command below), so we apply it to
// h264/hevc/av1 alongside VP9/VP8.
static BOOL SpliceKitURLImportVideoCodecNeedsTimestampRewrite(NSString *codecName) {
    NSString *normalized = SpliceKitURLImportTrimmedString(codecName).lowercaseString;
    if (normalized.length == 0) return NO;
    return [normalized isEqualToString:@"vp9"] ||
           [normalized isEqualToString:@"vp8"] ||
           [normalized isEqualToString:@"h264"] ||
           [normalized isEqualToString:@"avc"] ||
           [normalized isEqualToString:@"avc1"] ||
           [normalized isEqualToString:@"hevc"] ||
           [normalized isEqualToString:@"h265"] ||
           [normalized isEqualToString:@"av1"] ||
           [normalized isEqualToString:@"mpeg4"] ||
           [normalized isEqualToString:@"mpeg2video"];
}

static double SpliceKitURLImportParseFractionString(NSString *value) {
    NSString *trimmed = SpliceKitURLImportTrimmedString(value);
    if (trimmed.length == 0) return 0.0;

    NSRange slashRange = [trimmed rangeOfString:@"/"];
    if (slashRange.location != NSNotFound) {
        NSString *numeratorString = [trimmed substringToIndex:slashRange.location];
        NSString *denominatorString = [trimmed substringFromIndex:(slashRange.location + 1)];
        double numerator = numeratorString.doubleValue;
        double denominator = denominatorString.doubleValue;
        if (numerator > 0.0 && denominator > 0.0 && isfinite(numerator) && isfinite(denominator)) {
            return numerator / denominator;
        }
        return 0.0;
    }

    double scalar = trimmed.doubleValue;
    return (scalar > 0.0 && isfinite(scalar)) ? scalar : 0.0;
}

static NSString *SpliceKitURLImportCMTimeStringFromSeconds(double seconds, NSString *fallback) {
    if (!(seconds >= 0.0) || !isfinite(seconds)) return fallback ?: @"2400/2400s";
    int32_t timescale = 1000;
    int64_t value = llround(seconds * (double)timescale);
    if (value < 0) value = 0;
    return [NSString stringWithFormat:@"%lld/%ds", value, timescale];
}

static NSDictionary *SpliceKitURLImportFFprobeJSONForPath(NSString *path, NSString **outError) {
    NSString *ffprobe = SpliceKitURLImportFFprobePath();
    if (ffprobe.length == 0) {
        if (outError) {
            *outError = @"SpliceKit could not find ffprobe to inspect this Matroska/WebM source. Run `make url-import-tools` or put ffprobe in ~/Applications/SpliceKit/tools/.";
        }
        return nil;
    }

    NSTask *task = [[NSTask alloc] init];
    task.executableURL = [NSURL fileURLWithPath:ffprobe];
    task.arguments = @[
        @"-v", @"error",
        @"-show_streams",
        @"-show_format",
        @"-print_format", @"json",
        path,
    ];

    NSPipe *pipe = [NSPipe pipe];
    task.standardOutput = pipe;
    task.standardError = pipe;

    NSError *launchError = nil;
    if (![task launchAndReturnError:&launchError]) {
        if (outError) {
            *outError = launchError.localizedDescription ?: @"Could not launch ffprobe to inspect the source media.";
        }
        return nil;
    }

    NSData *data = [[pipe fileHandleForReading] readDataToEndOfFile];
    [task waitUntilExit];
    NSString *output = SpliceKitURLImportTrimmedString(SpliceKitURLImportStringFromData(data));
    if (task.terminationStatus != 0) {
        if (outError) {
            *outError = output.length > 0 ? output : @"ffprobe failed while inspecting the source media.";
        }
        return nil;
    }

    if (output.length == 0) {
        if (outError) *outError = @"ffprobe returned no metadata for the source media.";
        return nil;
    }

    NSData *jsonData = [output dataUsingEncoding:NSUTF8StringEncoding];
    NSError *jsonError = nil;
    id object = [NSJSONSerialization JSONObjectWithData:jsonData options:0 error:&jsonError];
    if (![object isKindOfClass:[NSDictionary class]]) {
        if (outError) {
            *outError = jsonError.localizedDescription ?: @"ffprobe returned malformed JSON.";
        }
        return nil;
    }
    return (NSDictionary *)object;
}

@implementation SpliceKitURLImportService (Normalization)

- (NSDictionary *)inspectMediaAtPath:(NSString *)path {
    NSString *safePath = SpliceKitURLImportTrimmedString(path);
    if (safePath.length == 0) {
        SpliceKit_log(@"[URLImport] inspectMediaAtPath received an empty path");
        return @{@"error": @"Downloaded media did not produce a usable local file path"};
    }

    BOOL exists = [[NSFileManager defaultManager] fileExistsAtPath:safePath];
    if (!exists) {
        SpliceKit_log(@"[URLImport] inspectMediaAtPath missing file at %@", safePath);
        return @{@"error": @"Downloaded media file could not be found on disk"};
    }

    SpliceKit_log(@"[URLImport] Inspecting media at %@", safePath);

    NSString *ext = [[safePath pathExtension] lowercaseString];
    BOOL isMP4Family = [@[@"mp4", @"mov", @"m4v"] containsObject:ext];
    BOOL isMatroskaFamily = [@[@"mkv", @"webm"] containsObject:ext];
    if (isMatroskaFamily) {
        NSString *probeError = nil;
        NSDictionary *probe = SpliceKitURLImportFFprobeJSONForPath(safePath, &probeError);
        if (![probe isKindOfClass:[NSDictionary class]]) {
            return @{@"error": probeError ?: @"SpliceKit could not inspect this Matroska/WebM source."};
        }

        NSArray *streams = [probe[@"streams"] isKindOfClass:[NSArray class]] ? probe[@"streams"] : @[];
        NSDictionary *format = [probe[@"format"] isKindOfClass:[NSDictionary class]] ? probe[@"format"] : @{};
        NSDictionary *videoStream = nil;
        NSDictionary *audioStream = nil;
        for (id item in streams) {
            if (![item isKindOfClass:[NSDictionary class]]) continue;
            NSDictionary *stream = (NSDictionary *)item;
            NSString *codecType = SpliceKitURLImportTrimmedString(stream[@"codec_type"]).lowercaseString;
            if (!videoStream && [codecType isEqualToString:@"video"]) {
                videoStream = stream;
            } else if (!audioStream && [codecType isEqualToString:@"audio"]) {
                audioStream = stream;
            }
        }

        if (!videoStream && !audioStream) {
            return @{@"error": @"Matroska/WebM source has no readable audio or video streams."};
        }

        NSString *videoCodecName = SpliceKitURLImportTrimmedString(videoStream[@"codec_name"]).lowercaseString;
        NSString *audioCodecName = SpliceKitURLImportTrimmedString(audioStream[@"codec_name"]).lowercaseString;
        BOOL videoCanStreamCopy = (videoStream != nil) &&
            SpliceKitURLImportVideoCodecCanStreamCopyToMP4(videoCodecName);
        BOOL audioCanStreamCopy = (audioStream == nil) ||
            SpliceKitURLImportAudioCodecCanStreamCopyToMP4(audioCodecName);
        // The shadow-MP4 path can always handle audio — if the codec can't
        // stream-copy into MP4, we transcode just the audio track to AAC and
        // still stream-copy the video. The gating decision is therefore on the
        // video side only.
        BOOL canStreamCopyToMP4 = videoCanStreamCopy;

        double fps = SpliceKitURLImportParseFractionString(videoStream[@"avg_frame_rate"]);
        if (!(fps > 0.0)) {
            fps = SpliceKitURLImportParseFractionString(videoStream[@"r_frame_rate"]);
        }

        int canonicalTimescale = 0;
        int canonicalFrameTicks = 0;
        BOOL hasCanonicalTiming = SpliceKitURLImportCanonicalFrameTimingForRate(fps,
                                                                                &canonicalTimescale,
                                                                                &canonicalFrameTicks);
        BOOL frameTimingLooksCanonical = hasCanonicalTiming &&
            fabs(fps - ((double)canonicalTimescale / (double)canonicalFrameTicks)) <= 0.05;

        NSString *duration = SpliceKitURLImportCMTimeStringFromSeconds([format[@"duration"] doubleValue],
                                                                       @"2400/2400s");
        NSString *frameDuration = hasCanonicalTiming
            ? [NSString stringWithFormat:@"%d/%ds", canonicalFrameTicks, canonicalTimescale]
            : @"100/2400s";

        NSMutableDictionary *info = [NSMutableDictionary dictionary];
        info[@"duration"] = duration;
        info[@"width"] = @([videoStream[@"width"] intValue] ?: 1920);
        info[@"height"] = @([videoStream[@"height"] intValue] ?: 1080);
        info[@"frameDuration"] = frameDuration;
        info[@"hasVideo"] = @(videoStream != nil);
        info[@"hasAudio"] = @(audioStream != nil);
        info[@"audioRate"] = @([audioStream[@"sample_rate"] intValue]);
        info[@"videoCodec"] = videoCodecName ?: @"";
        if (audioCodecName.length > 0) info[@"audioCodec"] = audioCodecName;
        if (canonicalTimescale > 0) info[@"canonicalFrameTimescale"] = @(canonicalTimescale);
        if (canonicalFrameTicks > 0) info[@"canonicalFrameTicks"] = @(canonicalFrameTicks);
        info[@"frameTimingLooksCanonical"] = @(frameTimingLooksCanonical);
        info[@"canStreamCopyToMP4"] = @(canStreamCopyToMP4);
        info[@"audioCanStreamCopy"] = @(audioCanStreamCopy);

        if (canStreamCopyToMP4) {
            info[@"requiresNormalization"] = @YES;
            BOOL rewriteTimestamps = hasCanonicalTiming &&
                SpliceKitURLImportVideoCodecNeedsTimestampRewrite(videoCodecName);
            // Matroska + VP9/VP8: ALWAYS rewrite timestamps to canonical CFR
            // rather than trusting avg_frame_rate to be representative.
            // MKV packets are typically millisecond-quantized, so individual
            // frame deltas alternate (42ms, 41ms, 42ms, ...) even when the
            // average looks like a clean 24000/1001. If we just stream-copy
            // those timestamps into MP4 (time_base ends up 1/16000), FCP
            // plays back with visible pacing artifacts. The setts bsf gives
            // us a proper 24000/1001 time_base with uniform deltas.
            // Other codecs (h264/hevc/av1) get the clean MP4 time_base from
            // ffmpeg's muxer directly; running setts on them would risk
            // breaking B-frame DTS ordering.
            info[@"normalizationMode"] = rewriteTimestamps
                ? @"remux_copy_rewrite_timestamps"
                : @"remux_copy";
        } else {
            info[@"requiresNormalization"] = @YES;
            info[@"normalizationMode"] = @"transcode";
        }
        return info;
    }

    NSURL *url = [NSURL fileURLWithPath:safePath];
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:url options:nil];
    NSArray<AVAssetTrack *> *videoTracks = [asset tracksWithMediaType:AVMediaTypeVideo];
    NSArray<AVAssetTrack *> *audioTracks = [asset tracksWithMediaType:AVMediaTypeAudio];
    CMTime duration = asset.duration;

    if (!CMTIME_IS_VALID(duration) || CMTIME_IS_INDEFINITE(duration) || duration.timescale <= 0 || duration.value <= 0) {
        return @{@"error": @"Downloaded media has no readable duration"};
    }

    AVAssetTrack *videoTrack = videoTracks.firstObject;
    AVAssetTrack *audioTrack = audioTracks.firstObject;
    BOOL requiresNormalization = !isMP4Family;
    NSString *normalizationMode = requiresNormalization ? @"transcode" : @"none";

    int width = 1920;
    int height = 1080;
    NSString *frameDuration = @"100/2400s";
    FourCharCode videoCodecType = SpliceKitURLImportVideoCodecType(videoTrack);
    NSString *videoCodec = SpliceKitURLImportFourCCString(videoCodecType);
    FourCharCode audioCodecType = SpliceKitURLImportAudioCodecType(audioTrack);
    NSString *audioCodec = SpliceKitURLImportFourCCString(audioCodecType);
    int canonicalTimescale = 0;
    int canonicalFrameTicks = 0;
    BOOL frameTimingLooksCanonical = NO;
    NSString *audioCodecLower = audioCodec.lowercaseString ?: @"";
    BOOL audioIsAACOrAbsent = (audioTrack == nil) ||
        [audioCodecLower containsString:@"aac"] ||
        [audioCodecLower isEqualToString:@"mp4a"];
    BOOL canStreamCopyToMP4 = (videoCodecType == 'vp09' || videoCodecType == 'vp08') &&
        audioIsAACOrAbsent;

    // MP4 muxed with the `hev1` sample-entry tag (parameter sets inline in the
    // bitstream) refuses to decode in AVFoundation / Final Cut / QuickTime —
    // Apple's stack only accepts `hvc1` (parameter sets in the extradata).
    // When we see hev1 in an MP4, flag it for stream-copy remux with the
    // existing `-tag:v hvc1` path. No timestamp rewrite: the source MP4 already
    // has clean sample-table timestamps, unlike Matroska.
    BOOL videoIsHEV1Tagged = isMP4Family && (videoCodecType == 'hev1');
    if (videoIsHEV1Tagged) {
        requiresNormalization = YES;
        normalizationMode = @"remux_copy";
        canStreamCopyToMP4 = YES;
    }

    if (videoTrack) {
        CGSize size = CGSizeApplyAffineTransform(videoTrack.naturalSize, videoTrack.preferredTransform);
        width = (int)fabs(size.width);
        height = (int)fabs(size.height);
        if (width <= 0) width = 1920;
        if (height <= 0) height = 1080;

        CMTime minFrameDuration = videoTrack.minFrameDuration;
        if (CMTIME_IS_VALID(minFrameDuration) && !CMTIME_IS_INDEFINITE(minFrameDuration) &&
            minFrameDuration.value > 0 && minFrameDuration.timescale > 0) {
            frameDuration = SpliceKitURLImportCMTimeString(minFrameDuration, frameDuration);
        } else if (videoTrack.nominalFrameRate > 0.0f) {
            int timescale = 2400;
            int value = (int)lrint((double)timescale / videoTrack.nominalFrameRate);
            if (value > 0) {
                frameDuration = [NSString stringWithFormat:@"%d/%ds", value, timescale];
            }
        }

        if (SpliceKitURLImportCanonicalFrameTimingForTrack(videoTrack,
                                                           &canonicalTimescale,
                                                           &canonicalFrameTicks) &&
            (videoCodecType == 'vp09' || videoCodecType == 'vp08')) {
            frameDuration = [NSString stringWithFormat:@"%d/%ds",
                             canonicalFrameTicks,
                             canonicalTimescale];
            frameTimingLooksCanonical = SpliceKitURLImportCMTimeMatchesRational(minFrameDuration,
                                                                                canonicalFrameTicks,
                                                                                canonicalTimescale);
            if (isMatroskaFamily && canStreamCopyToMP4) {
                requiresNormalization = YES;
                normalizationMode = frameTimingLooksCanonical
                    ? @"remux_copy"
                    : @"remux_copy_rewrite_timestamps";
            } else if (isMP4Family && !frameTimingLooksCanonical) {
                requiresNormalization = YES;
                normalizationMode = @"rewrite_timestamps";
            }
        }
    }

    NSMutableDictionary *info = [NSMutableDictionary dictionary];
    info[@"duration"] = SpliceKitURLImportCMTimeString(duration, @"2400/2400s");
    info[@"width"] = @(width);
    info[@"height"] = @(height);
    info[@"frameDuration"] = frameDuration;
    info[@"hasVideo"] = @(videoTrack != nil);
    info[@"hasAudio"] = @(audioTrack != nil);
    info[@"audioRate"] = @(audioTrack ? 48000 : 0);
    info[@"requiresNormalization"] = @(requiresNormalization);
    info[@"normalizationMode"] = normalizationMode;
    if (videoCodec.length > 0) info[@"videoCodec"] = videoCodec;
    if (audioCodec.length > 0) info[@"audioCodec"] = audioCodec;
    if (canonicalTimescale > 0) info[@"canonicalFrameTimescale"] = @(canonicalTimescale);
    if (canonicalFrameTicks > 0) info[@"canonicalFrameTicks"] = @(canonicalFrameTicks);
    info[@"frameTimingLooksCanonical"] = @(frameTimingLooksCanonical);
    info[@"canStreamCopyToMP4"] = @(canStreamCopyToMP4);
    return info;
}

- (void)normalizeJob:(SpliceKitURLImportJob *)job {
    NSString *sourcePath = SpliceKitURLImportTrimmedString(job.downloadPath);
    SpliceKit_log(@"[URLImport] normalizeJob starting for %@ with path %@",
                  job.jobID ?: @"<unknown>", sourcePath);
    NSDictionary *mediaInfo = [self inspectMediaAtPath:sourcePath];
    if (mediaInfo[@"error"]) {
        [self finishJob:job
                success:NO
                  state:SpliceKitURLImportStateFailed
                message:@"Downloaded file could not be inspected."
                  error:mediaInfo[@"error"]];
        return;
    }

    BOOL requiresNormalization = [mediaInfo[@"requiresNormalization"] boolValue];
    NSString *normalizationMode = SpliceKitURLImportTrimmedString(mediaInfo[@"normalizationMode"]);
    if (!requiresNormalization) {
        job.normalizedPath = sourcePath;
        [self importJobIntoFinalCut:job mediaInfo:mediaInfo];
        return;
    }

    if (SpliceKitURLImportNormalizationModeUsesStreamCopy(normalizationMode)) {
        NSString *ffmpeg = SpliceKitURLImportFFmpegPath();
        if (ffmpeg.length == 0) {
            NSString *operationLabel = [normalizationMode isEqualToString:@"remux_copy"] ||
                                       [normalizationMode isEqualToString:@"remux_copy_rewrite_timestamps"]
                ? @"stream-copy remuxing"
                : @"VP9 timestamp normalization";
            [self finishJob:job
                    success:NO
                      state:SpliceKitURLImportStateFailed
                    message:[NSString stringWithFormat:@"%@ requires ffmpeg.",
                             [operationLabel capitalizedString]]
                      error:@"SpliceKit could not find ffmpeg to normalize this media without transcoding. Run `make url-import-tools` or put ffmpeg in ~/Applications/SpliceKit/tools/."];
            return;
        }

        BOOL needsTimestampRewrite = SpliceKitURLImportNormalizationModeNeedsTimestampRewrite(normalizationMode);
        NSNumber *timescaleValue = mediaInfo[@"canonicalFrameTimescale"];
        NSNumber *frameTicksValue = mediaInfo[@"canonicalFrameTicks"];
        int canonicalTimescale = timescaleValue.intValue;
        int canonicalFrameTicks = frameTicksValue.intValue;
        if (needsTimestampRewrite && (canonicalTimescale <= 0 || canonicalFrameTicks <= 0)) {
            [self finishJob:job
                    success:NO
                      state:SpliceKitURLImportStateFailed
                    message:@"VP9 timestamp normalization could not determine a stable frame rate."
                      error:@"SpliceKit could not derive a canonical CFR time base for this VP9 source."];
            return;
        }

        NSString *progressMessage = nil;
        if ([normalizationMode isEqualToString:@"remux_copy_rewrite_timestamps"]) {
            progressMessage = @"Remuxing into MP4 and rewriting VP9 timestamps for Final Cut Pro...";
        } else if ([normalizationMode isEqualToString:@"remux_copy"]) {
            progressMessage = @"Remuxing into MP4 for Final Cut Pro...";
        } else {
            progressMessage = @"Rewriting VP9 timestamps for smoother Final Cut playback...";
        }
        [self updateJob:job state:SpliceKitURLImportStateNormalizing
                message:progressMessage
               progress:0.82];

        NSString *outputExtension = SpliceKitURLImportOutputExtensionForNormalizationMode(normalizationMode);
        NSString *outputName = [NSString stringWithFormat:@"%@.%@",
            SpliceKitURLImportSanitizeFilename(job.clipName ?: @"Imported Clip"),
            outputExtension];
        NSString *outputPath = [self pathForFilename:outputName directory:[self normalizedDirectory]];
        [[NSFileManager defaultManager] removeItemAtPath:outputPath error:nil];

        BOOL audioCanStreamCopy = ![mediaInfo[@"audioCanStreamCopy"] isKindOfClass:[NSNumber class]] ||
            [mediaInfo[@"audioCanStreamCopy"] boolValue];
        NSString *videoCodec = SpliceKitURLImportTrimmedString(mediaInfo[@"videoCodec"]).lowercaseString;
        BOOL videoIsHEVC = [videoCodec isEqualToString:@"hevc"] ||
                           [videoCodec isEqualToString:@"h265"] ||
                           [videoCodec isEqualToString:@"hev1"] ||
                           [videoCodec isEqualToString:@"hvc1"];

        NSTask *task = [[NSTask alloc] init];
        task.executableURL = [NSURL fileURLWithPath:ffmpeg];
        // Map only the first video and audio track explicitly. `-map 0` would
        // pull subtitle and attachment streams into the MP4 mux and fail on
        // any container (e.g. MKV with a subrip subtitle track, or WebM with
        // an embedded image attachment) that isn't valid inside ISO BMFF.
        NSMutableArray *arguments = [NSMutableArray arrayWithArray:@[
            @"-hide_banner",
            @"-y",
            @"-i", sourcePath,
            @"-map", @"0:v:0",
            @"-map", @"0:a:0?",
            @"-c:v", @"copy",
        ]];
        if (videoIsHEVC) {
            // Apple's AVFoundation / Final Cut / QuickTime stack only decodes
            // HEVC when the MP4 sample-entry is `hvc1` (parameter sets in
            // extradata). Matroska's HEVC comes out as `hev1` by default from
            // ffmpeg — which plays in VLC but refuses to open in FCP. Force
            // the Apple-friendly tag.
            [arguments addObjectsFromArray:@[@"-tag:v", @"hvc1"]];
        }
        if (audioCanStreamCopy) {
            [arguments addObjectsFromArray:@[@"-c:a", @"copy"]];
        } else {
            [arguments addObjectsFromArray:@[
                @"-c:a", @"aac",
                @"-b:a", @"192k",
                @"-ac", @"2",
            ]];
        }
        if (needsTimestampRewrite) {
            // B-frame-safe CFR timestamp rewrite.
            //   DTS = N * frameTicks — packets arrive in decode (DTS) order
            //     so the packet index N is already the decode index.
            //   PTS = DTS + round((src_pts - src_dts) in source frames) * frameTicks
            //     preserves h264/hevc/av1 B-frame display order. The round()
            //     snaps the offset to a whole frame-duration, cancelling the
            //     millisecond quantization in the source MKV — without it the
            //     output timestamps inherit the 42/41ms source jitter. The
            //     conversion chain: `(PTS-DTS)*TB` is the offset in seconds,
            //     times `canonicalTimescale/canonicalFrameTicks` (= fps) yields
            //     the offset in source frames, round() snaps to whole frames,
            //     times `canonicalFrameTicks` converts back to output ticks.
            //   For VP9/VP8 the source PTS always equals DTS, so the offset
            //     term collapses to 0 and this reduces to `pts=N*frameTicks`.
            NSString *settsArg = [NSString stringWithFormat:
                @"setts=time_base=1/%d:dts=N*%d:pts=N*%d+round((PTS-DTS)*TB*%d/%d)*%d:duration=%d",
                canonicalTimescale,
                canonicalFrameTicks,
                canonicalFrameTicks,
                canonicalTimescale,
                canonicalFrameTicks,
                canonicalFrameTicks,
                canonicalFrameTicks];
            [arguments addObjectsFromArray:@[@"-bsf:v", settsArg]];
        }
        [arguments addObjectsFromArray:@[@"-movflags", @"+faststart", outputPath]];
        task.arguments = arguments;

        NSPipe *pipe = [NSPipe pipe];
        task.standardOutput = pipe;
        task.standardError = pipe;

        NSMutableString *logBuffer = [NSMutableString string];
        NSFileHandle *readHandle = [pipe fileHandleForReading];
        readHandle.readabilityHandler = ^(NSFileHandle *handle) {
            NSData *data = [handle availableData];
            if (data.length == 0) return;
            NSString *chunk = SpliceKitURLImportStringFromData(data);
            if (chunk.length == 0) return;
            @synchronized (logBuffer) {
                [logBuffer appendString:chunk];
            }
        };

        task.terminationHandler = ^(__unused NSTask *finishedTask) {
            readHandle.readabilityHandler = nil;
            NSData *tail = [readHandle readDataToEndOfFile];
            if (tail.length > 0) {
                NSString *tailString = SpliceKitURLImportStringFromData(tail);
                @synchronized (logBuffer) {
                    [logBuffer appendString:tailString ?: @""];
                }
            }

            @synchronized (job) {
                if (job.resolverTask == task) job.resolverTask = nil;
            }

            if (job.cancelled) {
                [self finishJob:job
                        success:NO
                          state:SpliceKitURLImportStateCancelled
                        message:@"URL import was cancelled during media normalization."
                          error:nil];
                return;
            }

            NSString *fullLog = nil;
            @synchronized (logBuffer) {
                fullLog = [logBuffer copy];
            }
            NSString *trimmedLog = SpliceKitURLImportTrimmedString(fullLog);

            if (task.terminationStatus != 0) {
                [self finishJob:job
                        success:NO
                          state:SpliceKitURLImportStateFailed
                        message:@"Media normalization failed."
                          error:(trimmedLog.length > 0 ? trimmedLog : @"ffmpeg failed while normalizing the source media.")];
                return;
            }

            NSDictionary *rewrittenInfo = [self inspectMediaAtPath:outputPath];
            if (rewrittenInfo[@"error"]) {
                [self finishJob:job
                        success:NO
                          state:SpliceKitURLImportStateFailed
                        message:@"Normalized media could not be inspected."
                          error:rewrittenInfo[@"error"]];
                return;
            }

            dispatch_async(self.stateQueue, ^{
                job.normalizedPath = outputPath;
                job.updatedAt = [NSDate date];
            });

            NSMutableDictionary *normalizedInfo = [rewrittenInfo mutableCopy];
            normalizedInfo[@"requiresNormalization"] = @NO;
            normalizedInfo[@"normalizationMode"] = @"none";
            [self importJobIntoFinalCut:job mediaInfo:normalizedInfo];
        };

        NSError *launchError = nil;
        @synchronized (job) {
            job.resolverTask = task;
        }
        if (![task launchAndReturnError:&launchError]) {
            @synchronized (job) {
                if (job.resolverTask == task) job.resolverTask = nil;
            }
            [self finishJob:job
                    success:NO
                      state:SpliceKitURLImportStateFailed
                    message:@"Media normalization could not start."
                      error:(launchError.localizedDescription ?: @"Could not launch ffmpeg for stream-copy normalization.")];
            return;
        }
        return;
    }

    [self updateJob:job state:SpliceKitURLImportStateNormalizing
            message:@"Normalizing media for Final Cut Pro..."
           progress:0.82];

    NSURL *sourceURL = [NSURL fileURLWithPath:sourcePath];
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:sourceURL options:nil];
    AVAssetExportSession *export = [[AVAssetExportSession alloc] initWithAsset:asset
                                                                    presetName:AVAssetExportPresetHighestQuality];
    if (!export) {
        [self finishJob:job
                success:NO
                  state:SpliceKitURLImportStateFailed
                message:@"Media normalization could not start."
                  error:@"Could not create AVAssetExportSession for this file."];
        return;
    }

    NSString *outputName = [NSString stringWithFormat:@"%@.mov",
        SpliceKitURLImportSanitizeFilename(job.clipName ?: @"Imported Clip")];
    NSString *outputPath = [self pathForFilename:outputName directory:[self normalizedDirectory]];
    [[NSFileManager defaultManager] removeItemAtPath:outputPath error:nil];

    export.outputURL = [NSURL fileURLWithPath:outputPath];
    export.outputFileType = [export.supportedFileTypes containsObject:AVFileTypeQuickTimeMovie]
        ? AVFileTypeQuickTimeMovie
        : export.supportedFileTypes.firstObject;
    export.shouldOptimizeForNetworkUse = YES;

    dispatch_async(self.stateQueue, ^{
        job.exportSession = export;
    });

    [export exportAsynchronouslyWithCompletionHandler:^{
        switch (export.status) {
            case AVAssetExportSessionStatusCompleted: {
                dispatch_async(self.stateQueue, ^{
                    job.normalizedPath = outputPath;
                    job.transcoded = YES;
                    job.exportSession = nil;
                });
                NSMutableDictionary *normalizedInfo = [mediaInfo mutableCopy];
                normalizedInfo[@"requiresNormalization"] = @NO;
                [self importJobIntoFinalCut:job mediaInfo:normalizedInfo];
                break;
            }
            case AVAssetExportSessionStatusCancelled:
                [self finishJob:job
                        success:NO
                          state:SpliceKitURLImportStateCancelled
                        message:@"URL import was cancelled during normalization."
                          error:nil];
                break;
            default: {
                NSString *errorMessage = export.error.localizedDescription ?: @"Media normalization failed.";
                [self finishJob:job
                        success:NO
                          state:SpliceKitURLImportStateFailed
                        message:@"Media normalization failed."
                          error:errorMessage];
                break;
            }
        }
    }];
}

@end
