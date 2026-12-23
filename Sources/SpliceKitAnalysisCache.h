#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// Results of analyzing a media file, kept in ~/Library/Caches/SpliceKit/analysis.
// All functions are thread-safe. Values must be JSON containers.

// Identifies one analysis of one version of a file: its resolved path, file ID, size and
// modification time, the parameters, and the size and modification time of the tool, if any.
// Returns nil if the media file or the tool cannot be read; callers then skip the cache.
NSString * _Nullable SpliceKitAnalysisCache_key(NSString *kind, NSString *mediaPath,
                                                NSDictionary *parameters, NSString * _Nullable toolPath);

id _Nullable SpliceKitAnalysisCache_get(NSString * _Nullable key);

// Build the key before the analysis and again after it, and store only if both are equal:
// otherwise the file changed while it was being read.
void SpliceKitAnalysisCache_put(NSString * _Nullable key, id value);

NS_ASSUME_NONNULL_END
