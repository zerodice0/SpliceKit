#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, SpliceKitTemplateAnswer) {
    SpliceKitTemplateUnknown,
    SpliceKitTemplateNo,
    SpliceKitTemplateYes,
};

FOUNDATION_EXPORT BOOL SpliceKit_isMotionTemplateExtension(NSString *extension);

@interface SpliceKitTemplateIndex : NSObject
@property (nonatomic, readonly) NSUInteger entryCount;

+ (nullable instancetype)buildAtPath:(NSString *)path reason:(NSString *_Nullable *_Nullable)reason;
+ (nullable instancetype)buildAtPath:(NSString *)path background:(BOOL)background
                             reason:(NSString *_Nullable *_Nullable)reason;

// The optional predicate filters output, not traversal. Its argument is the path extension.
- (NSDirectoryEnumerator<NSString *> *)enumeratorPassing:
    (BOOL (^_Nullable)(NSString *extension))predicate;
- (SpliceKitTemplateAnswer)existsAtPath:(NSString *)path;
// Nil means the original Foundation call must answer. Lookups do not normalize paths.
- (nullable NSDate *)modificationDateAtPath:(NSString *)path;
- (nullable NSString *)displayNameAtPath:(NSString *)path;

- (BOOL)appendSnapshotToData:(NSMutableData *)data;
+ (nullable instancetype)indexAtPath:(NSString *)path fromData:(NSData *)data range:(NSRange)range;
- (BOOL)matchesTemplatesInIndex:(SpliceKitTemplateIndex *)other
               bundleExtension:(BOOL (^_Nullable)(NSString *extension))isBundleExtension;
@end

NS_ASSUME_NONNULL_END
