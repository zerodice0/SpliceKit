//
//  SpliceKitURLImport.m
//  Tracks URL import jobs and handles downloads with the URL import service.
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

static NSString *SpliceKitURLImportSharedBaseDirectory(void) {
    return SpliceKitURLImportEnsureDirectory([NSHomeDirectory()
        stringByAppendingPathComponent:@"Library/Application Support/SpliceKit/URLImports"]);
}

NSString *SpliceKitURLImportSharedDownloadsDirectory(void) {
    return SpliceKitURLImportEnsureDirectory([SpliceKitURLImportSharedBaseDirectory()
        stringByAppendingPathComponent:@"downloads"]);
}

NSString *SpliceKitURLImportNormalizedDirectoryPath(void) {
    static NSString *path;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        path = [NSHomeDirectory() stringByAppendingPathComponent:
            @"Library/Application Support/SpliceKit/URLImports/normalized"];
    });
    return path;
}

NSString *SpliceKitURLImportSharedNormalizedDirectory(void) {
    return SpliceKitURLImportEnsureDirectory(SpliceKitURLImportNormalizedDirectoryPath());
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
        if ([job isFinished]) return;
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
        if ([job isFinished]) return;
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

- (void)failJob:(SpliceKitURLImportJob *)job exception:(NSException *)exception {
    SpliceKit_log(@"[URLImport] %@: %@", exception.name, exception.reason);
    if (job) {
        [self finishJob:job success:NO state:SpliceKitURLImportStateFailed
                message:@"URL import failed." error:exception.reason];
    }
}

#pragma mark - NSURLSessionDownloadDelegate

- (SpliceKitURLImportJob *)jobForTask:(NSURLSessionTask *)task remove:(BOOL)remove {
    NSNumber *identifier = @(task.taskIdentifier);
    __block SpliceKitURLImportJob *job;
    dispatch_sync(self.stateQueue, ^{
        NSString *jobID = self.taskToJob[identifier];
        job = jobID ? self.jobs[jobID] : nil;
        if (remove) {
            [self.taskToJob removeObjectForKey:identifier];
            job.downloadTask = nil;
        }
    });
    return job;
}

- (void)URLSession:(NSURLSession *)session
      downloadTask:(NSURLSessionDownloadTask *)downloadTask
      didWriteData:(int64_t)bytesWritten
 totalBytesWritten:(int64_t)totalBytesWritten
totalBytesExpectedToWrite:(int64_t)totalBytesExpectedToWrite {
    SpliceKitURLImportJob *job = nil;
    @try {
        job = [self jobForTask:downloadTask remove:NO];
        if (!job || totalBytesExpectedToWrite <= 0) return;
        double fraction = (double)totalBytesWritten / (double)totalBytesExpectedToWrite;
        double progress = 0.05 + MIN(MAX(fraction, 0.0), 1.0) * 0.65;
        NSString *message = [NSString stringWithFormat:@"Downloading media... %.0f%%", fraction * 100.0];
        [self updateJob:job state:SpliceKitURLImportStateDownloading message:message progress:progress];
    } @catch (NSException *exception) {
        [self failJob:job exception:exception];
    }
}

- (void)URLSession:(NSURLSession *)session
      downloadTask:(NSURLSessionDownloadTask *)downloadTask
didFinishDownloadingToURL:(NSURL *)location {
    SpliceKitURLImportJob *job = nil;
    @try {
        job = [self jobForTask:downloadTask remove:YES];
        if (!job || job.cancelled) return;
        NSString *filename = [self filenameForJob:job response:downloadTask.response];
        NSString *destinationPath = [self pathForFilename:filename directory:[self downloadsDirectory]];
        NSError *moveError = nil;
        if (![[NSFileManager defaultManager] moveItemAtURL:location
                toURL:[NSURL fileURLWithPath:destinationPath] error:&moveError]) {
            [self finishJob:job success:NO state:SpliceKitURLImportStateFailed
                    message:@"Downloaded file could not be moved into the SpliceKit cache."
                      error:moveError.localizedDescription];
            return;
        }
        SpliceKitURLImportJob *downloadedJob = job;
        dispatch_sync(self.stateQueue, ^{
            downloadedJob.downloadPath = destinationPath;
            if (downloadedJob.titleOverride.length == 0) {
                downloadedJob.clipName = destinationPath.lastPathComponent.stringByDeletingPathExtension;
            }
        });
        [self normalizeJob:job];
    } @catch (NSException *exception) {
        [self failJob:job exception:exception];
    }
}

- (void)URLSession:(NSURLSession *)session
              task:(NSURLSessionTask *)task
didCompleteWithError:(NSError *)error {
    if (!error) return;
    SpliceKitURLImportJob *job = nil;
    @try {
        job = [self jobForTask:task remove:YES];
        if (!job) return;
        BOOL cancelled = error.code == NSURLErrorCancelled || job.cancelled;
        [self finishJob:job success:NO
                  state:cancelled ? SpliceKitURLImportStateCancelled : SpliceKitURLImportStateFailed
                message:cancelled ? @"URL import was cancelled." : @"Download failed."
                  error:cancelled ? nil : error.localizedDescription];
    } @catch (NSException *exception) {
        [self failJob:job exception:exception];
    }
}

@end
