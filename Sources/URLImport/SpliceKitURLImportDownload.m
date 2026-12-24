//
//  SpliceKitURLImportDownload.m
//  Validates import requests, coordinates downloads, and exposes job operations to RPC.
//

#import "SpliceKitURLImportInternal.h"

@implementation SpliceKitURLImportService (Download)

- (NSDictionary *)validationError:(NSString *)message {
    return @{@"success": @NO, @"error": message ?: @"Invalid request"};
}

- (NSString *)resolvedModeFromParams:(NSDictionary *)params {
    NSString *mode = [SpliceKitURLImportTrimmedString(params[@"mode"]) lowercaseString];
    NSString *timelineAction = [SpliceKitURLImportTrimmedString(params[@"timeline_action"]) lowercaseString];

    if (timelineAction.length > 0 && ![timelineAction isEqualToString:@"none"]) {
        if ([timelineAction isEqualToString:@"append"] ||
            [timelineAction isEqualToString:@"append_to_timeline"]) {
            return @"append_to_timeline";
        }
        if ([timelineAction isEqualToString:@"start"] ||
            [timelineAction isEqualToString:@"insert_at_start"] ||
            [timelineAction isEqualToString:@"insert_at_timeline_start"]) {
            return @"insert_at_timeline_start";
        }
        if ([timelineAction isEqualToString:@"insert"] ||
            [timelineAction isEqualToString:@"insert_at_playhead"]) {
            return @"insert_at_playhead";
        }
    }

    if ([mode isEqualToString:@"append"] || [mode isEqualToString:@"append_to_timeline"]) {
        return @"append_to_timeline";
    }
    if ([mode isEqualToString:@"start"] || [mode isEqualToString:@"insert_at_start"] ||
        [mode isEqualToString:@"insert_at_timeline_start"]) {
        return @"insert_at_timeline_start";
    }
    if ([mode isEqualToString:@"insert"] || [mode isEqualToString:@"insert_at_playhead"] ||
        [mode isEqualToString:@"timeline"]) {
        return @"insert_at_playhead";
    }
    return @"import_only";
}

- (id<SpliceKitURLResolver>)resolverForURL:(NSURL *)url {
    for (id<SpliceKitURLResolver> resolver in self.resolvers) {
        if ([resolver canResolveURL:url]) {
            return resolver;
        }
    }
    return nil;
}

- (NSString *)defaultClipNameForURL:(NSURL *)url titleOverride:(NSString *)titleOverride {
    if (titleOverride.length > 0) return SpliceKitURLImportSanitizeFilename(titleOverride);

    NSString *fromPath = [[url lastPathComponent] stringByDeletingPathExtension];
    if (fromPath.length > 0) return SpliceKitURLImportSanitizeFilename(fromPath);

    NSString *host = url.host ?: @"Imported Clip";
    return SpliceKitURLImportSanitizeFilename(host);
}

- (NSString *)pathForFilename:(NSString *)filename directory:(NSString *)directory {
    return SpliceKitURLImportUniquePathForFilename(filename, directory);
}

- (NSString *)filenameForJob:(SpliceKitURLImportJob *)job response:(NSURLResponse *)response {
    NSString *suggested = response.suggestedFilename ?: @"";
    NSString *ext = [[suggested pathExtension] lowercaseString];
    if (ext.length == 0) {
        ext = [[[NSURL URLWithString:job.sourceURL] pathExtension] lowercaseString];
    }
    if (ext.length == 0) ext = @"mp4";
    NSString *base = SpliceKitURLImportSanitizeFilename(job.clipName ?: @"Imported Clip");
    return [NSString stringWithFormat:@"%@.%@", base, ext];
}

- (void)beginDownloadForJob:(SpliceKitURLImportJob *)job downloadURL:(NSURL *)downloadURL {
    [self updateJob:job state:SpliceKitURLImportStateDownloading
            message:@"Downloading media..."
           progress:0.05];
    NSURLSessionDownloadTask *task = [self.session downloadTaskWithURL:downloadURL];
    __block BOOL registered = NO;
    dispatch_sync(self.stateQueue, ^{
        if ([job isFinished]) return;
        job.downloadTask = task;
        self.taskToJob[@(task.taskIdentifier)] = job.jobID;
        registered = YES;
    });
    if (registered && !job.cancelled) [task resume];
    else [task cancel];
}

- (NSDictionary *)startImportWithParams:(NSDictionary *)params waitForCompletion:(BOOL)wait {
    if (wait && [NSThread isMainThread]) {
        return [self validationError:@"Synchronous URL import is not available on the main thread."];
    }
    NSString *rawURLString = SpliceKitURLImportTrimmedString(params[@"url"]);
    NSString *urlString = SpliceKitURLImportNormalizeURLString(params[@"url"]);
    if (urlString.length == 0) return [self validationError:@"url parameter required"];
    if (rawURLString.length > 0 && ![rawURLString isEqualToString:urlString]) {
        SpliceKit_log(@"[URLImport] Normalized pasted URL from '%@' to '%@'", rawURLString, urlString);
    }

    NSURL *url = [NSURL URLWithString:urlString];
    if (!url || url.scheme.length == 0 || url.host.length == 0) {
        return [self validationError:@"Invalid URL. Provide a full https:// or http:// media URL."];
    }

    id<SpliceKitURLResolver> resolver = [self resolverForURL:url];
    if (!resolver) {
        return [self validationError:
            @"Unsupported URL source. This build supports direct .mp4/.mov/.m4v/.webm/.mkv links plus YouTube and Vimeo URLs through yt-dlp."];
    }

    SpliceKitURLImportJob *job = [[SpliceKitURLImportJob alloc] init];
    job.jobID = [[NSUUID UUID] UUIDString];
    job.sourceURL = urlString;
    job.sourceType = [resolver sourceType];
    job.mode = [self resolvedModeFromParams:params];
    job.targetEvent = SpliceKitURLImportTrimmedString(params[@"target_event"]);
    job.titleOverride = SpliceKitURLImportTrimmedString(params[@"title"]);
    job.highestQuality = [SpliceKit_jsonNumber(params[@"highest_quality"]) boolValue];
    job.clipName = [self defaultClipNameForURL:url titleOverride:job.titleOverride];
    job.progress = 0.01;
    job.message = @"Resolving URL...";
    job.state = SpliceKitURLImportStateResolving;

    dispatch_sync(self.stateQueue, ^{
        self.jobs[job.jobID] = job;
    });

    [resolver resolveURL:url
                     job:job
                progress:^(NSString *message, double progress) {
                    NSString *state = SpliceKitURLImportStateResolving;
                    NSString *lowerMessage = [SpliceKitURLImportString(message) lowercaseString];
                    if ([lowerMessage containsString:@"downloading"]) {
                        state = SpliceKitURLImportStateDownloading;
                    } else if ([lowerMessage containsString:@"converting"] ||
                               [lowerMessage containsString:@"normalizing"] ||
                               [lowerMessage containsString:@"inspecting media"]) {
                        state = SpliceKitURLImportStateNormalizing;
                    }
                    [self updateJob:job
                              state:state
                            message:message
                           progress:progress];
                }
              completion:^(NSURL *downloadURL,
                           NSString *resolvedTitle,
                           NSString *localPath,
                           NSString *errorMessage) {
        if (job.cancelled) return;

        if (errorMessage.length > 0 || (!downloadURL && localPath.length == 0)) {
            [self finishJob:job
                    success:NO
                      state:SpliceKitURLImportStateFailed
                    message:@"Could not resolve the media URL."
                      error:errorMessage ?: @"Resolver returned no download URL."];
            return;
        }

        dispatch_sync(self.stateQueue, ^{
            if ([job isFinished]) return;
            if (resolvedTitle.length > 0 && job.titleOverride.length == 0) {
                job.clipName = SpliceKitURLImportSanitizeFilename(resolvedTitle);
            }
            if (localPath.length > 0) {
                job.downloadPath = localPath;
                if (job.titleOverride.length == 0) {
                    NSString *downloadName = localPath.lastPathComponent.stringByDeletingPathExtension;
                    if (downloadName.length > 0) job.clipName = SpliceKitURLImportSanitizeFilename(downloadName);
                }
            }
        });

        if (localPath.length > 0) {
            [self updateJob:job
                      state:SpliceKitURLImportStateNormalizing
                    message:@"Download complete. Inspecting media..."
                   progress:0.78];
            [self normalizeJob:job];
            return;
        }

        [self beginDownloadForJob:job downloadURL:downloadURL];
    }];

    if (!wait) return [self statusForJobID:job.jobID];

    NSTimeInterval requested = [SpliceKit_jsonNumber(params[@"timeout_seconds"]) doubleValue];
    NSTimeInterval timeout = requested > 0 ? MIN(requested, 3600.0) : 900.0;

    dispatch_semaphore_wait(job.completionSemaphore,
        dispatch_time(DISPATCH_TIME_NOW, (int64_t)(timeout * NSEC_PER_SEC)));
    return [self statusForJobID:job.jobID];
}

- (NSDictionary *)statusForJobID:(NSString *)jobID {
    __block NSDictionary *snapshot = nil;
    dispatch_sync(self.stateQueue, ^{
        SpliceKitURLImportJob *job = self.jobs[jobID];
        snapshot = job ? [job snapshot] : nil;
    });
    return snapshot ?: @{@"success": @NO, @"error": @"Unknown job_id"};
}

- (NSDictionary *)cancelJobID:(NSString *)jobID {
    __block NSDictionary *snapshot = nil;
    __block NSURLSessionDownloadTask *download = nil;
    __block AVAssetExportSession *export = nil;
    dispatch_sync(self.stateQueue, ^{
        SpliceKitURLImportJob *job = self.jobs[jobID];
        if (!job) {
            snapshot = @{@"success": @NO, @"error": @"Unknown job_id"};
            return;
        }
        if (![job isFinished]) {
            job.cancelled = YES;
            download = job.downloadTask;
            job.downloadTask = nil;
            export = job.exportSession;
            job.exportSession = nil;
            job.state = SpliceKitURLImportStateCancelled;
            job.message = @"Cancelled";
            job.updatedAt = [NSDate date];
            dispatch_semaphore_signal(job.completionSemaphore);
        }
        snapshot = [job snapshot];
    });
    if (download || export) {
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            @try {
                [download cancel];
                [export cancelExport];
            } @catch (NSException *exception) {
                SpliceKit_log(@"[URLImport] Cancel: %@", exception.reason);
            }
        });
    }
    return snapshot;
}

@end

NSDictionary *SpliceKitURLImport_start(NSDictionary *params) {
    return [[SpliceKitURLImportService sharedService] startImportWithParams:params waitForCompletion:NO];
}

NSDictionary *SpliceKitURLImport_importSync(NSDictionary *params) {
    return [[SpliceKitURLImportService sharedService] startImportWithParams:params waitForCompletion:YES];
}

NSDictionary *SpliceKitURLImport_status(NSDictionary *params) {
    NSString *jobID = SpliceKitURLImportTrimmedString(params[@"job_id"]);
    if (jobID.length == 0) return @{@"success": @NO, @"error": @"job_id parameter required"};
    return [[SpliceKitURLImportService sharedService] statusForJobID:jobID];
}

NSDictionary *SpliceKitURLImport_cancel(NSDictionary *params) {
    NSString *jobID = SpliceKitURLImportTrimmedString(params[@"job_id"]);
    if (jobID.length == 0) return @{@"success": @NO, @"error": @"job_id parameter required"};
    return [[SpliceKitURLImportService sharedService] cancelJobID:jobID];
}
