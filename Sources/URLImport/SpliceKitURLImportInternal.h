//
//  SpliceKitURLImportInternal.h
//  Private job, resolver, and service declarations for the URL ingest pipeline.
//

#ifndef SpliceKitURLImportInternal_h
#define SpliceKitURLImportInternal_h

#import "SpliceKitURLImport.h"
#import "SpliceKit.h"
#import <AppKit/AppKit.h>
#import <AVFoundation/AVFoundation.h>
#import <sys/clonefile.h>
#import <sys/stat.h>
#import <fcntl.h>
#import <unistd.h>
#import <errno.h>

@interface SpliceKitURLImportJob : NSObject
@property (nonatomic, copy) NSString *jobID;
@property (nonatomic, copy) NSString *sourceURL;
@property (nonatomic, copy) NSString *sourceType;
@property (nonatomic, copy) NSString *state;
@property (nonatomic, copy) NSString *message;
@property (nonatomic, copy) NSString *mode;
@property (nonatomic, copy) NSString *targetEvent;
@property (nonatomic, copy) NSString *titleOverride;
@property (nonatomic, copy) NSString *clipName;
@property (nonatomic, copy) NSString *downloadPath;
@property (nonatomic, copy) NSString *normalizedPath;
@property (nonatomic, copy) NSString *errorMessage;
@property (nonatomic, assign) double progress;
@property (nonatomic, assign) BOOL success;
@property (nonatomic, assign) BOOL imported;
@property (nonatomic, assign) BOOL timelineInserted;
@property (nonatomic, assign) BOOL transcoded;
@property (atomic, assign) BOOL cancelled;
@property (nonatomic, assign) BOOL highestQuality;
@property (nonatomic, strong) NSDate *createdAt;
@property (nonatomic, strong) NSDate *updatedAt;
@property (nonatomic, strong) NSURLSessionDownloadTask *downloadTask;
@property (nonatomic, strong) AVAssetExportSession *exportSession;
@property (nonatomic) dispatch_semaphore_t completionSemaphore;
- (NSDictionary *)snapshot;
- (BOOL)isFinished;
@end

typedef void (^SpliceKitURLImportResolverProgressBlock)(NSString *message, double progress);

typedef void (^SpliceKitURLImportResolverCompletionBlock)(NSURL *downloadURL,
                                                          NSString *resolvedTitle,
                                                          NSString *localPath,
                                                          NSString *errorMessage);

@protocol SpliceKitURLResolver <NSObject>
- (NSString *)sourceType;
- (BOOL)canResolveURL:(NSURL *)url;
- (void)resolveURL:(NSURL *)url
               job:(SpliceKitURLImportJob *)job
          progress:(SpliceKitURLImportResolverProgressBlock)progress
        completion:(SpliceKitURLImportResolverCompletionBlock)completion;
@end

@interface SpliceKitDirectFileResolver : NSObject <SpliceKitURLResolver>
@end

@interface SpliceKitYouTubeResolver : NSObject <SpliceKitURLResolver>
@end

@interface SpliceKitVimeoResolver : NSObject <SpliceKitURLResolver>
@end

@interface SpliceKitURLImportService : NSObject <NSURLSessionDownloadDelegate>
@property (nonatomic, strong) NSURLSession *session;
@property (nonatomic, strong) dispatch_queue_t stateQueue;
@property (nonatomic, strong) NSMutableDictionary<NSString *, SpliceKitURLImportJob *> *jobs;
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, NSString *> *taskToJob;
@property (nonatomic, strong) NSArray<id<SpliceKitURLResolver>> *resolvers;
+ (instancetype)sharedService;
@end

@interface SpliceKitURLImportService ()
- (NSString *)normalizedDirectory;
- (void)updateJob:(SpliceKitURLImportJob *)job state:(NSString *)state message:(NSString *)message progress:(double)progress;
- (void)finishJob:(SpliceKitURLImportJob *)job success:(BOOL)success state:(NSString *)state message:(NSString *)message error:(NSString *)errorMessage;
- (void)failJob:(SpliceKitURLImportJob *)job exception:(NSException *)exception;
@end

@interface SpliceKitURLImportService (Download)
- (NSString *)pathForFilename:(NSString *)filename directory:(NSString *)directory;
- (NSString *)filenameForJob:(SpliceKitURLImportJob *)job response:(NSURLResponse *)response;
- (NSDictionary *)cancelJobID:(NSString *)jobID;
- (NSDictionary *)statusForJobID:(NSString *)jobID;
- (NSDictionary *)startImportWithParams:(NSDictionary *)params waitForCompletion:(BOOL)wait;
@end

@interface SpliceKitURLImportService (Normalization)
- (void)normalizeJob:(SpliceKitURLImportJob *)job;
@end

@interface SpliceKitURLImportService (NormalizationInspection)
- (NSDictionary *)inspectMediaAtPath:(NSString *)path;
- (NSDictionary *)inspectLocalMediaAtPath:(NSString *)path;
@end

@interface SpliceKitURLImportService (FinalCut)
- (void)importJobIntoFinalCut:(SpliceKitURLImportJob *)job mediaInfo:(NSDictionary *)mediaInfo;
@end

#pragma GCC visibility push(hidden)

// SpliceKitURLImport.m
extern NSString * const SpliceKitURLImportStateResolving;
extern NSString * const SpliceKitURLImportStateDownloading;
extern NSString * const SpliceKitURLImportStateNormalizing;
extern NSString * const SpliceKitURLImportStateImporting;
extern NSString * const SpliceKitURLImportStateInserting;
extern NSString * const SpliceKitURLImportStateCompleted;
extern NSString * const SpliceKitURLImportStateFailed;
extern NSString * const SpliceKitURLImportStateCancelled;
NSString *SpliceKitURLImportString(id value);
NSArray *SpliceKitURLImportArrayFromContainer(id value);
NSString *SpliceKitURLImportTrimmedString(id value);
NSString *SpliceKitURLImportNormalizeURLString(id value);
NSString *SpliceKitURLImportSanitizeFilename(NSString *input);
NSString *SpliceKitURLImportSharedDownloadsDirectory(void);
NSString *SpliceKitURLImportSharedNormalizedDirectory(void);
NSString *SpliceKitURLImportNormalizedDirectoryPath(void);
NSString *SpliceKitURLImportUniquePathForFilename(NSString *filename, NSString *directory);
NSString *SpliceKitURLImportStringFromData(NSData *data);

// SpliceKitURLImportTools.m
NSString *SpliceKitURLImportYTDLPPath(void);
NSString *SpliceKitURLImportFFmpegPath(void);
NSString *SpliceKitURLImportFFprobePath(void);
NSData *SpliceKitURLImportRunTool(NSString *path, NSArray<NSString *> *arguments,
    NSTimeInterval timeout, BOOL timeoutOnIdle, SpliceKitURLImportJob *job, void (^consumeOutput)(NSData *),
    NSString **outError);

// SpliceKitURLImportNormalization.m
BOOL SpliceKitURLImportNormalizationModeUsesStreamCopy(NSString *mode);
NSArray<NSString *> *SpliceKitURLImportRemuxArguments(NSString *source, NSString *output, NSDictionary *info);

// SpliceKitURLImportLocalMedia.m
BOOL SpliceKitURLImportPlanLocalURLs(NSArray *urls, NSDictionary<NSURL *, NSURL *> **outReady);
void SpliceKitURLImportWithPreparedURLs(NSDictionary<NSURL *, NSURL *> *ready, dispatch_block_t work);
BOOL SpliceKitURLImportIsResuming(void);
NSDictionary<NSURL *, NSURL *> *SpliceKitURLImportFreshRewrites(NSDictionary<NSURL *, NSURL *> *map);
NSDictionary<NSURL *, NSURL *> *SpliceKitURLImportPrepareLocalURLs(NSArray *urls, NSString **outError);

// SpliceKitURLImportHooksFileImporter.m
void SpliceKitURLImportPrepareWithProgress(NSArray *urls, NSWindow *window,
    NSString *(^resume)(NSDictionary<NSURL *, NSURL *> *));
void SpliceKitURLImport_installFileImporterHooks(void);

#pragma GCC visibility pop

#endif
