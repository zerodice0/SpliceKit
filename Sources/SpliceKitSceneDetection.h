#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// Synchronous worker result with a deadline. Call off the main thread.
NSArray<NSDictionary *> * _Nullable SpliceKit_analyzeSceneChanges(
    NSURL *mediaURL, double threshold, double sampleInterval,
    double * _Nullable duration, int * _Nullable sampledFrames,
    NSString * _Nullable * _Nullable errorMessage);

NS_ASSUME_NONNULL_END
