//
//  SpliceKitURLImport.m
//  Owns the native URL ingest service and job state for SpliceKit.
//  Provides shared settings and helpers and handles URL session delegate callbacks.
//

#import "SpliceKitURLImportInternal.h"

static NSString * const SpliceKitURLImportStateQueued = @"queued";
NSString * const SpliceKitURLImportStateResolving = @"resolving";
NSString * const SpliceKitURLImportStateDownloading = @"downloading";
NSString * const SpliceKitURLImportStateNormalizing = @"normalizing";
NSString * const SpliceKitURLImportStateImporting = @"importing";
NSString * const SpliceKitURLImportStateInserting = @"inserting";
NSString * const SpliceKitURLImportStateCompleted = @"completed";
NSString * const SpliceKitURLImportStateFailed = @"failed";
NSString * const SpliceKitURLImportStateCancelled = @"cancelled";

NSString *SpliceKitURLImportString(id value) {
    return [value isKindOfClass:[NSString class]] ? value : @"";
}

NSArray *SpliceKitURLImportArrayFromContainer(id value) {
    if (!value || value == (id)kCFNull) return @[];
    if ([value isKindOfClass:[NSArray class]]) return value;

    SEL allObjectsSel = NSSelectorFromString(@"allObjects");
    if ([value respondsToSelector:allObjectsSel]) {
        id allObjects = ((id (*)(id, SEL))objc_msgSend)(value, allObjectsSel);
        if ([allObjects isKindOfClass:[NSArray class]]) return allObjects;
    }

    SEL countSel = @selector(count);
    SEL objectAtIndexSel = @selector(objectAtIndex:);
    if ([value respondsToSelector:countSel] && [value respondsToSelector:objectAtIndexSel]) {
        NSUInteger count = ((NSUInteger (*)(id, SEL))objc_msgSend)(value, countSel);
        NSMutableArray *items = [NSMutableArray arrayWithCapacity:count];
        for (NSUInteger i = 0; i < count; i++) {
            id item = ((id (*)(id, SEL, NSUInteger))objc_msgSend)(value, objectAtIndexSel, i);
            if (item) [items addObject:item];
        }
        return items;
    }

    return @[];
}

static NSString *SpliceKitURLImportDiagnosticString(id value) {
    if (!value || value == [NSNull null]) return @"";
    if ([value isKindOfClass:[NSString class]]) return value;
    if ([value isKindOfClass:[NSNumber class]]) return [value stringValue];
    if ([value isKindOfClass:[NSDictionary class]]) {
        NSString *message = SpliceKitURLImportString(value[@"message"]);
        if (message.length > 0) return message;
        if ([NSJSONSerialization isValidJSONObject:value]) {
            NSData *json = [NSJSONSerialization dataWithJSONObject:value options:0 error:nil];
            NSString *jsonString = SpliceKitURLImportStringFromData(json);
            if (jsonString.length > 0) return jsonString;
        }
    }
    if ([value isKindOfClass:[NSArray class]] && [NSJSONSerialization isValidJSONObject:value]) {
        NSData *json = [NSJSONSerialization dataWithJSONObject:value options:0 error:nil];
        NSString *jsonString = SpliceKitURLImportStringFromData(json);
        if (jsonString.length > 0) return jsonString;
    }
    NSString *description = [[value description] copy];
    return [description isKindOfClass:[NSString class]] ? description : @"";
}

NSString *SpliceKitURLImportTrimmedString(id value) {
    return [SpliceKitURLImportString(value)
        stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

NSString *SpliceKitURLImportNormalizeURLString(id value) {
    NSString *raw = SpliceKitURLImportTrimmedString(value);
    if (raw.length == 0) return @"";

    NSError *detectorError = nil;
    NSDataDetector *detector = [NSDataDetector dataDetectorWithTypes:NSTextCheckingTypeLink
                                                               error:&detectorError];
    if (!detectorError && detector) {
        NSTextCheckingResult *match = [detector firstMatchInString:raw
                                                           options:0
                                                             range:NSMakeRange(0, raw.length)];
        if (match.URL.absoluteString.length > 0) {
            return match.URL.absoluteString;
        }
    }

    NSArray<NSString *> *parts = [raw componentsSeparatedByCharactersInSet:
        [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSMutableString *joined = [NSMutableString string];
    for (NSString *part in parts) {
        if (part.length > 0) [joined appendString:part];
    }
    return [joined copy];
}

NSString *SpliceKitURLImportSanitizeFilename(NSString *input) {
    NSString *trimmed = SpliceKitURLImportTrimmedString(input);
    if (trimmed.length == 0) return @"Imported Clip";

    NSCharacterSet *bad = [NSCharacterSet characterSetWithCharactersInString:@"/:\\?%*|\"<>"];
    NSArray<NSString *> *parts = [trimmed componentsSeparatedByCharactersInSet:bad];
    NSString *joined = [[parts componentsJoinedByString:@"-"]
        stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];

    while ([joined containsString:@"  "]) {
        joined = [joined stringByReplacingOccurrencesOfString:@"  " withString:@" "];
    }
    while ([joined containsString:@"--"]) {
        joined = [joined stringByReplacingOccurrencesOfString:@"--" withString:@"-"];
    }

    if (joined.length == 0) return @"Imported Clip";
    return joined;
}

static NSString *SpliceKitURLImportEnsureDirectory(NSString *path) {
    if (path.length == 0) return @"";
    [[NSFileManager defaultManager] createDirectoryAtPath:path
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:nil];
    return path;
}

static NSString *SpliceKitURLImportToolsDirectory(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:@"Applications/SpliceKit/tools"];
}

static NSString *SpliceKitURLImportSharedBaseDirectory(void) {
    return SpliceKitURLImportEnsureDirectory([NSHomeDirectory()
        stringByAppendingPathComponent:@"Library/Application Support/SpliceKit/URLImports"]);
}

NSString *SpliceKitURLImportSharedDownloadsDirectory(void) {
    return SpliceKitURLImportEnsureDirectory([SpliceKitURLImportSharedBaseDirectory()
        stringByAppendingPathComponent:@"downloads"]);
}

NSString *SpliceKitURLImportSharedNormalizedDirectory(void) {
    return SpliceKitURLImportEnsureDirectory([SpliceKitURLImportSharedBaseDirectory()
        stringByAppendingPathComponent:@"normalized"]);
}

BOOL SpliceKitURLImportPathIsWithinDirectory(NSString *path, NSString *directory) {
    NSString *standardPath = [SpliceKitURLImportTrimmedString(path) stringByStandardizingPath];
    NSString *standardDirectory = [SpliceKitURLImportTrimmedString(directory) stringByStandardizingPath];
    if (standardPath.length == 0 || standardDirectory.length == 0) return NO;
    if ([standardPath isEqualToString:standardDirectory]) return YES;
    NSString *prefix = [standardDirectory hasSuffix:@"/"]
        ? standardDirectory
        : [standardDirectory stringByAppendingString:@"/"];
    return [standardPath hasPrefix:prefix];
}

NSString *SpliceKitURLImportUniquePathForFilename(NSString *filename, NSString *directory) {
    NSString *base = [[filename stringByDeletingPathExtension] copy];
    NSString *ext = [[filename pathExtension] lowercaseString];
    NSString *candidate = filename;
    NSInteger suffix = 1;

    while ([[NSFileManager defaultManager] fileExistsAtPath:[directory stringByAppendingPathComponent:candidate]]) {
        candidate = ext.length > 0
            ? [NSString stringWithFormat:@"%@-%ld.%@", base, (long)suffix, ext]
            : [NSString stringWithFormat:@"%@-%ld", base, (long)suffix];
        suffix++;
    }

    return [directory stringByAppendingPathComponent:candidate];
}

static void SpliceKitURLImportAddExecutableCandidate(NSMutableOrderedSet<NSString *> *candidates,
                                                     NSString *path) {
    NSString *trimmed = [SpliceKitURLImportTrimmedString(path) stringByStandardizingPath];
    if (trimmed.length > 0) [candidates addObject:trimmed];
}

static NSString *SpliceKitURLImportExecutablePath(NSArray<NSString *> *candidates) {
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *path in candidates) {
        if ([fm isExecutableFileAtPath:path]) return path;
    }
    return nil;
}

static NSString *SpliceKitURLImportExecutablePathFromLoginShell(NSString *name) {
    NSString *trimmedName = SpliceKitURLImportTrimmedString(name);
    if (trimmedName.length == 0) return nil;

    NSFileManager *fm = [NSFileManager defaultManager];
    NSMutableOrderedSet<NSString *> *shells = [NSMutableOrderedSet orderedSet];
    NSString *preferredShell = [NSProcessInfo processInfo].environment[@"SHELL"];
    if ([fm isExecutableFileAtPath:preferredShell]) {
        [shells addObject:[preferredShell stringByStandardizingPath]];
    }
    for (NSString *candidate in @[@"/bin/zsh", @"/bin/bash", @"/bin/sh"]) {
        if ([fm isExecutableFileAtPath:candidate]) [shells addObject:candidate];
    }

    NSString *command = [NSString stringWithFormat:@"command -v %@ 2>/dev/null || which %@ 2>/dev/null",
                         trimmedName, trimmedName];
    for (NSString *shellPath in shells) {
        NSTask *task = [[NSTask alloc] init];
        task.executableURL = [NSURL fileURLWithPath:shellPath];
        task.arguments = @[@"-lc", command];

        NSPipe *pipe = [NSPipe pipe];
        task.standardOutput = pipe;
        task.standardError = pipe;

        NSError *launchError = nil;
        if (![task launchAndReturnError:&launchError]) {
            continue;
        }

        [task waitUntilExit];
        NSData *data = [[pipe fileHandleForReading] readDataToEndOfFile];
        NSString *output = SpliceKitURLImportStringFromData(data);
        NSArray<NSString *> *lines = [output componentsSeparatedByCharactersInSet:
            [NSCharacterSet newlineCharacterSet]];
        for (NSString *line in lines) {
            NSString *resolved = [SpliceKitURLImportTrimmedString(line) stringByStandardizingPath];
            if ([fm isExecutableFileAtPath:resolved]) return resolved;
        }
    }

    return nil;
}

static NSString *SpliceKitURLImportDependencyPath(NSString *toolName,
                                                  NSString *overrideEnvVar) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSMutableOrderedSet<NSString *> *candidates = [NSMutableOrderedSet orderedSet];
    NSString *home = NSHomeDirectory();
    NSString *tools = SpliceKitURLImportToolsDirectory();

    SpliceKitURLImportAddExecutableCandidate(candidates,
        [NSProcessInfo processInfo].environment[overrideEnvVar]);
    SpliceKitURLImportAddExecutableCandidate(candidates,
        [tools stringByAppendingPathComponent:toolName]);

    NSString *processPath = [NSProcessInfo processInfo].environment[@"PATH"];
    for (NSString *directory in [processPath componentsSeparatedByString:@":"]) {
        NSString *trimmed = SpliceKitURLImportTrimmedString(directory);
        if (trimmed.length == 0) continue;
        SpliceKitURLImportAddExecutableCandidate(candidates,
            [trimmed stringByAppendingPathComponent:toolName]);
    }

    for (NSString *directory in @[
        [home stringByAppendingPathComponent:@".local/bin"],
        [home stringByAppendingPathComponent:@".pyenv/shims"],
        [home stringByAppendingPathComponent:@".asdf/shims"],
        [home stringByAppendingPathComponent:@".nix-profile/bin"],
        @"/nix/var/nix/profiles/default/bin",
        @"/opt/homebrew/bin",
        @"/usr/local/bin",
        @"/opt/local/bin",
        @"/usr/bin",
    ]) {
        SpliceKitURLImportAddExecutableCandidate(candidates,
            [directory stringByAppendingPathComponent:toolName]);
    }

    NSString *resolvedFromShell = SpliceKitURLImportExecutablePathFromLoginShell(toolName);
    if ([fm isExecutableFileAtPath:resolvedFromShell]) {
        SpliceKitURLImportAddExecutableCandidate(candidates, resolvedFromShell);
    }

    return SpliceKitURLImportExecutablePath(candidates.array);
}

NSString *SpliceKitURLImportYTDLPPath(void) {
    return SpliceKitURLImportDependencyPath(@"yt-dlp", @"SPLICEKIT_YTDLP_PATH");
}

NSString *SpliceKitURLImportFFmpegPath(void) {
    return SpliceKitURLImportDependencyPath(@"ffmpeg", @"SPLICEKIT_FFMPEG_PATH");
}

NSString *SpliceKitURLImportFFprobePath(void) {
    return SpliceKitURLImportDependencyPath(@"ffprobe", @"SPLICEKIT_FFPROBE_PATH");
}

NSString *SpliceKitURLImportStringFromData(NSData *data) {
    if (data.length == 0) return @"";
    NSString *string = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (string.length > 0) return string;
    string = [[NSString alloc] initWithData:data encoding:NSISOLatin1StringEncoding];
    return string ?: @"";
}

@implementation SpliceKitURLImportJob

- (instancetype)init {
    self = [super init];
    if (self) {
        _createdAt = [NSDate date];
        _updatedAt = [NSDate date];
        _completionSemaphore = dispatch_semaphore_create(0);
        _state = SpliceKitURLImportStateQueued;
        _message = @"Queued";
    }
    return self;
}

- (NSDictionary *)snapshot {
    NSMutableDictionary *result = [NSMutableDictionary dictionary];
    result[@"job_id"] = self.jobID ?: @"";
    result[@"success"] = @(self.success);
    result[@"state"] = SpliceKitURLImportDiagnosticString(self.state);
    result[@"progress"] = @((self.progress < 0.0) ? 0.0 : (self.progress > 1.0 ? 1.0 : self.progress));
    result[@"source_url"] = SpliceKitURLImportDiagnosticString(self.sourceURL);
    result[@"source_type"] = SpliceKitURLImportDiagnosticString(self.sourceType ?: @"unknown");
    result[@"mode"] = SpliceKitURLImportDiagnosticString(self.mode ?: @"import_only");
    result[@"target_event"] = SpliceKitURLImportDiagnosticString(self.targetEvent);
    result[@"title"] = SpliceKitURLImportDiagnosticString(self.clipName);
    result[@"download_path"] = SpliceKitURLImportDiagnosticString(self.downloadPath);
    result[@"normalized_path"] = SpliceKitURLImportDiagnosticString(self.normalizedPath);
    result[@"transcoded"] = @(self.transcoded);
    result[@"imported"] = @(self.imported);
    result[@"timeline_inserted"] = @(self.timelineInserted);
    result[@"message"] = SpliceKitURLImportDiagnosticString(self.message);
    result[@"created_at"] = @([self.createdAt timeIntervalSince1970]);
    result[@"updated_at"] = @([self.updatedAt timeIntervalSince1970]);
    NSString *errorText = SpliceKitURLImportDiagnosticString(self.errorMessage);
    if (errorText.length > 0) result[@"error"] = errorText;
    return result;
}

- (BOOL)isFinished {
    return [self.state isEqualToString:SpliceKitURLImportStateCompleted] ||
           [self.state isEqualToString:SpliceKitURLImportStateFailed] ||
           [self.state isEqualToString:SpliceKitURLImportStateCancelled];
}

@end

@implementation SpliceKitURLImportService

+ (instancetype)sharedService {
    static SpliceKitURLImportService *service = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        service = [[self alloc] init];
    });
    return service;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _stateQueue = dispatch_queue_create("com.splicekit.urlimport.state", DISPATCH_QUEUE_SERIAL);
        _jobs = [NSMutableDictionary dictionary];
        _taskToJob = [NSMutableDictionary dictionary];
        _resolvers = @[
            [[SpliceKitDirectFileResolver alloc] init],
            [[SpliceKitYouTubeResolver alloc] init],
            [[SpliceKitVimeoResolver alloc] init],
        ];

        NSURLSessionConfiguration *config = [NSURLSessionConfiguration defaultSessionConfiguration];
        config.timeoutIntervalForRequest = 120.0;
        config.timeoutIntervalForResource = 1800.0;
        config.HTTPMaximumConnectionsPerHost = 4;

        NSOperationQueue *delegateQueue = [[NSOperationQueue alloc] init];
        delegateQueue.maxConcurrentOperationCount = 1;
        _session = [NSURLSession sessionWithConfiguration:config delegate:self delegateQueue:delegateQueue];
    }
    return self;
}

- (NSString *)baseDirectory {
    NSString *path = [NSHomeDirectory() stringByAppendingPathComponent:
        @"Library/Application Support/SpliceKit/URLImports"];
    [[NSFileManager defaultManager] createDirectoryAtPath:path
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:nil];
    return path;
}

- (NSString *)downloadsDirectory {
    NSString *path = [[self baseDirectory] stringByAppendingPathComponent:@"downloads"];
    [[NSFileManager defaultManager] createDirectoryAtPath:path
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:nil];
    return path;
}

- (NSString *)normalizedDirectory {
    return SpliceKitURLImportSharedNormalizedDirectory();
}

- (void)updateJob:(SpliceKitURLImportJob *)job
            state:(NSString *)state
          message:(NSString *)message
         progress:(double)progress {
    dispatch_async(self.stateQueue, ^{
        NSString *safeState = SpliceKitURLImportDiagnosticString(state);
        NSString *safeMessage = SpliceKitURLImportDiagnosticString(message);
        if (safeState.length > 0) job.state = safeState;
        if (safeMessage.length > 0) job.message = safeMessage;
        if (progress >= 0.0) job.progress = progress;
        job.updatedAt = [NSDate date];
    });
}

- (void)finishJob:(SpliceKitURLImportJob *)job
          success:(BOOL)success
            state:(NSString *)state
          message:(NSString *)message
            error:(NSString *)errorMessage {
    dispatch_async(self.stateQueue, ^{
        job.success = success;
        NSString *safeState = SpliceKitURLImportDiagnosticString(state);
        NSString *safeMessage = SpliceKitURLImportDiagnosticString(message);
        NSString *safeError = SpliceKitURLImportDiagnosticString(errorMessage);
        job.state = safeState.length > 0
            ? safeState
            : (success ? SpliceKitURLImportStateCompleted : SpliceKitURLImportStateFailed);
        job.message = safeMessage.length > 0
            ? safeMessage
            : (success ? @"Completed" : @"Failed");
        job.errorMessage = safeError;
        job.progress = success ? 1.0 : job.progress;
        job.updatedAt = [NSDate date];
        dispatch_semaphore_signal(job.completionSemaphore);
    });
}

#pragma mark - NSURLSessionDownloadDelegate
- (void)URLSession:(NSURLSession *)session
      downloadTask:(NSURLSessionDownloadTask *)downloadTask
 didWriteData:(int64_t)bytesWritten
totalBytesWritten:(int64_t)totalBytesWritten
totalBytesExpectedToWrite:(int64_t)totalBytesExpectedToWrite {
    (void)session;
    __block SpliceKitURLImportJob *job = nil;
    dispatch_sync(self.stateQueue, ^{
        NSString *jobID = self.taskToJob[@(downloadTask.taskIdentifier)];
        job = jobID ? self.jobs[jobID] : nil;
    });
    if (!job || totalBytesExpectedToWrite <= 0) return;

    double fraction = (double)totalBytesWritten / (double)totalBytesExpectedToWrite;
    double progress = 0.05 + MIN(MAX(fraction, 0.0), 1.0) * 0.65;
    NSString *message = [NSString stringWithFormat:@"Downloading media... %.0f%%", fraction * 100.0];
    [self updateJob:job state:SpliceKitURLImportStateDownloading message:message progress:progress];
}

- (void)URLSession:(NSURLSession *)session
      downloadTask:(NSURLSessionDownloadTask *)downloadTask
didFinishDownloadingToURL:(NSURL *)location {
    (void)session;
    __block SpliceKitURLImportJob *job = nil;
    dispatch_sync(self.stateQueue, ^{
        NSString *jobID = self.taskToJob[@(downloadTask.taskIdentifier)];
        job = jobID ? self.jobs[jobID] : nil;
        [self.taskToJob removeObjectForKey:@(downloadTask.taskIdentifier)];
        if (job) job.downloadTask = nil;
    });
    if (!job || job.cancelled) return;

    NSString *filename = [self filenameForJob:job response:downloadTask.response];
    NSString *destinationPath = [self pathForFilename:filename directory:[self downloadsDirectory]];
    NSError *moveError = nil;
    [[NSFileManager defaultManager] removeItemAtPath:destinationPath error:nil];
    [[NSFileManager defaultManager] moveItemAtURL:location
                                            toURL:[NSURL fileURLWithPath:destinationPath]
                                            error:&moveError];
    if (moveError) {
        [self finishJob:job
                success:NO
                  state:SpliceKitURLImportStateFailed
                message:@"Downloaded file could not be moved into the SpliceKit cache."
                  error:moveError.localizedDescription];
        return;
    }

    job.downloadPath = destinationPath;
    if (job.titleOverride.length == 0) {
        NSString *downloadName = [[destinationPath lastPathComponent] stringByDeletingPathExtension];
        if (downloadName.length > 0) {
            job.clipName = SpliceKitURLImportSanitizeFilename(downloadName);
        }
    }

    [self normalizeJob:job];
}

- (void)URLSession:(NSURLSession *)session
              task:(NSURLSessionTask *)task
didCompleteWithError:(NSError *)error {
    (void)session;
    if (!error) return;

    __block SpliceKitURLImportJob *job = nil;
    dispatch_sync(self.stateQueue, ^{
        NSString *jobID = self.taskToJob[@(task.taskIdentifier)];
        job = jobID ? self.jobs[jobID] : nil;
        [self.taskToJob removeObjectForKey:@(task.taskIdentifier)];
        if (job) job.downloadTask = nil;
    });
    if (!job || [job isFinished]) return;

    NSString *state = (error.code == NSURLErrorCancelled || job.cancelled)
        ? SpliceKitURLImportStateCancelled
        : SpliceKitURLImportStateFailed;
    NSString *message = [state isEqualToString:SpliceKitURLImportStateCancelled]
        ? @"URL import was cancelled."
        : @"Download failed.";
    [self finishJob:job
            success:NO
              state:state
            message:message
              error:[state isEqualToString:SpliceKitURLImportStateCancelled] ? nil : error.localizedDescription];
}

@end
