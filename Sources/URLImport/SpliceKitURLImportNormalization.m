//
//  SpliceKitURLImportNormalization.m
//  Remuxes or transcodes downloaded media for Final Cut Pro.
//

#import "SpliceKitURLImportInternal.h"
#import <stdio.h>

BOOL SpliceKitURLImportNormalizationModeUsesStreamCopy(NSString *mode) {
    return [mode isEqualToString:@"rewrite_timestamps"] ||
           [mode isEqualToString:@"remux_copy"] ||
           [mode isEqualToString:@"remux_copy_rewrite_timestamps"];
}

NSArray<NSString *> *SpliceKitURLImportRemuxArguments(NSString *source, NSString *output,
                                                     NSDictionary *info) {
    NSString *mode = info[@"normalizationMode"];
    NSMutableArray<NSString *> *arguments = [NSMutableArray arrayWithArray:@[
        @"-nostdin", @"-hide_banner", @"-nostats", @"-progress", @"pipe:1", @"-y", @"-i", source,
        @"-map", @"0:v:0", @"-map", @"0:a:0?", @"-c:v", @"copy",
    ]];
    NSString *codec = SpliceKitURLImportTrimmedString(info[@"videoCodec"]).lowercaseString;
    if ([@[@"hevc", @"h265", @"hev1", @"hvc1"] containsObject:codec]) {
        [arguments addObjectsFromArray:@[@"-tag:v", @"hvc1"]];
    }
    if (![info[@"audioCanStreamCopy"] isKindOfClass:[NSNumber class]] ||
        [info[@"audioCanStreamCopy"] boolValue]) {
        [arguments addObjectsFromArray:@[@"-c:a", @"copy"]];
    } else {
        [arguments addObjectsFromArray:@[@"-c:a", @"aac", @"-b:a", @"192k", @"-ac", @"2"]];
    }
    if ([mode isEqualToString:@"rewrite_timestamps"] || [mode isEqualToString:@"remux_copy_rewrite_timestamps"]) {
        int timescale = [info[@"canonicalFrameTimescale"] intValue];
        int ticks = [info[@"canonicalFrameTicks"] intValue];
        if (timescale <= 0 || ticks <= 0) return nil;
        // Preserve the PTS-DTS offset in whole frames when replacing the time base.
        NSString *setts = [NSString stringWithFormat:
            @"setts=time_base=1/%d:dts=N*%d:pts=N*%d+round((PTS-DTS)*TB*%d/%d)*%d:duration=%d",
            timescale, ticks, ticks, timescale, ticks, ticks, ticks];
        [arguments addObjectsFromArray:@[@"-bsf:v", setts]];
    }
    [arguments addObjectsFromArray:@[@"-movflags", @"+faststart", output]];
    return arguments;
}

@implementation SpliceKitURLImportService (Normalization)

- (void)failNormalization:(SpliceKitURLImportJob *)job error:(NSString *)error {
    [self finishJob:job success:NO state:SpliceKitURLImportStateFailed
            message:@"Media normalization failed." error:error];
}

- (void)completeNormalization:(SpliceKitURLImportJob *)job path:(NSString *)path
                    mediaInfo:(NSDictionary *)mediaInfo transcoded:(BOOL)transcoded {
    if (job.cancelled) return;
    dispatch_sync(self.stateQueue, ^{
        job.normalizedPath = path;
        job.transcoded = transcoded;
    });
    [self importJobIntoFinalCut:job mediaInfo:mediaInfo];
}

- (void)normalizeJobOnWorker:(SpliceKitURLImportJob *)job {
    if (job.cancelled) return;
    NSString *sourcePath = SpliceKitURLImportTrimmedString(job.downloadPath);
    NSDictionary *mediaInfo = [self inspectMediaAtPath:sourcePath];
    if (mediaInfo[@"error"]) {
        [self failNormalization:job error:mediaInfo[@"error"]];
        return;
    }
    if (![mediaInfo[@"requiresNormalization"] boolValue]) {
        [self completeNormalization:job path:sourcePath mediaInfo:mediaInfo transcoded:NO];
        return;
    }
    if (job.cancelled) return;

    NSString *mode = mediaInfo[@"normalizationMode"];
    BOOL remux = SpliceKitURLImportNormalizationModeUsesStreamCopy(mode);
    NSString *outputName = [NSString stringWithFormat:@"%@.%@",
        SpliceKitURLImportSanitizeFilename(job.clipName ?: @"Imported Clip"), remux ? @"mp4" : @"mov"];
    NSString *directory = [self normalizedDirectory];
    NSString *outputPath = [self pathForFilename:outputName directory:directory];
    [self updateJob:job state:SpliceKitURLImportStateNormalizing
            message:remux ? @"Remuxing into MP4 for Final Cut Pro..." : @"Normalizing media for Final Cut Pro..."
           progress:0.82];

    if (remux) {
        NSString *ffmpeg = SpliceKitURLImportFFmpegPath();
        if (!ffmpeg.length) {
            [self failNormalization:job error:@"Could not find ffmpeg. Run `make url-import-tools` or install ffmpeg in ~/Applications/SpliceKit/tools/."];
            return;
        }
        NSString *temporary = [directory stringByAppendingPathComponent:[NSString stringWithFormat:
            @".remux-%@.mp4", job.jobID]];
        @try {
            NSArray *args = SpliceKitURLImportRemuxArguments(sourcePath, temporary, mediaInfo);
            if (!args) {
                [self failNormalization:job error:@"Could not derive a canonical frame rate for this source."];
                return;
            }
            NSString *error = nil;
            if (!SpliceKitURLImportRunTool(ffmpeg, args, 600, YES, job, nil, &error)) {
                if (!job.cancelled) [self failNormalization:job error:error];
                return;
            }
            NSDictionary *rewrittenInfo = [self inspectMediaAtPath:temporary];
            if (rewrittenInfo[@"error"]) {
                [self failNormalization:job error:rewrittenInfo[@"error"]];
                return;
            }
            if (renamex_np(temporary.fileSystemRepresentation, outputPath.fileSystemRepresentation, RENAME_EXCL) != 0) {
                [self failNormalization:job error:@"Could not publish the normalized file."];
                return;
            }
            NSMutableDictionary *normalizedInfo = [rewrittenInfo mutableCopy];
            normalizedInfo[@"requiresNormalization"] = @NO;
            normalizedInfo[@"normalizationMode"] = @"none";
            [self completeNormalization:job path:outputPath mediaInfo:normalizedInfo transcoded:NO];
        } @finally {
            unlink(temporary.fileSystemRepresentation);
        }
        return;
    }

    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:sourcePath] options:nil];
    AVAssetExportSession *export = [[AVAssetExportSession alloc] initWithAsset:asset
                                                                    presetName:AVAssetExportPresetHighestQuality];
    if (!export) {
        [self failNormalization:job error:@"Could not create an export session for this file."];
        return;
    }
    export.outputURL = [NSURL fileURLWithPath:outputPath];
    export.outputFileType = [export.supportedFileTypes containsObject:AVFileTypeQuickTimeMovie]
        ? AVFileTypeQuickTimeMovie : export.supportedFileTypes.firstObject;
    export.shouldOptimizeForNetworkUse = YES;

    dispatch_sync(self.stateQueue, ^{
        if (!job.cancelled) job.exportSession = export;
    });
    if (job.cancelled) return;
    [export exportAsynchronouslyWithCompletionHandler:^{
        @try {
            dispatch_sync(self.stateQueue, ^{
                if (job.exportSession == export) job.exportSession = nil;
            });
            if (job.cancelled) return;
            switch (export.status) {
                case AVAssetExportSessionStatusCompleted: {
                    NSMutableDictionary *normalizedInfo = [mediaInfo mutableCopy];
                    normalizedInfo[@"requiresNormalization"] = @NO;
                    [self completeNormalization:job path:outputPath mediaInfo:normalizedInfo transcoded:YES];
                    break;
                }
                case AVAssetExportSessionStatusCancelled:
                    [self finishJob:job success:NO state:SpliceKitURLImportStateCancelled
                            message:@"URL import was cancelled during normalization." error:nil];
                    break;
                default:
                    [self failNormalization:job error:export.error.localizedDescription ?: @"Export failed."];
                    break;
            }
        } @catch (NSException *exception) {
            [self failJob:job exception:exception];
        }
    }];
    if (job.cancelled) [export cancelExport];
}

- (void)normalizeJob:(SpliceKitURLImportJob *)job {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @try {
            [self normalizeJobOnWorker:job];
        } @catch (NSException *exception) {
            [self failJob:job exception:exception];
        }
    });
}

@end
