#import "SpliceKitTemplateIndex.h"

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT NSString *SpliceKit_templateCacheDirectory(void);

@interface SpliceKitTemplateCache : NSObject
@property (nonatomic, readonly) NSString *filePath;
- (nullable instancetype)initWithPath:(NSString *)path directory:(NSString *)directory
                               reason:(NSString *_Nullable *_Nullable)reason;
- (BOOL)captureBeforeWalkWithReason:(NSString *_Nullable *_Nullable)reason;
- (nullable SpliceKitTemplateIndex *)readWithReason:(NSString *_Nullable *_Nullable)reason
                                historyMilliseconds:(double *_Nullable)historyMilliseconds;
- (dispatch_group_t)saveIndex:(SpliceKitTemplateIndex *)index;
@end

@interface SpliceKitTemplatePrefetch : NSObject
+ (instancetype)startAtPath:(NSString *)path cacheDirectory:(nullable NSString *)directory allowCached:(BOOL)allowCached;
- (nullable SpliceKitTemplateIndex *)awaitWithReason:(NSString *_Nullable *_Nullable)reason cached:(BOOL *_Nullable)cached;
@end

NS_ASSUME_NONNULL_END
