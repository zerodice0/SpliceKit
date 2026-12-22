#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

NSArray<NSDictionary *> * _Nullable SpliceKit_analyzeSceneChanges(
    NSURL *mediaURL, double threshold, double sampleInterval,
    double *duration, int *sampledFrames, NSString * _Nullable * _Nullable errorMessage);

NS_ASSUME_NONNULL_END
