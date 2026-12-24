//
//  SpliceKitFlexMusicInternal.h
//  Provides server interfaces for the FlexMusic catalog, timing and output handlers.
//

#ifndef SpliceKitFlexMusicInternal_h
#define SpliceKitFlexMusicInternal_h

#import "SpliceKitServerInternal.h"

#pragma GCC visibility push(hidden)

NSString *SpliceKit_flexMusicDurationError(double seconds);
id SpliceKit_resolveFlexMusicSong(NSString *handle, NSString *songUID);
id SpliceKit_flexMusicRendition(id song, double seconds, NSDictionary *defaultOptions);
double SpliceKit_flexMusicFittedSeconds(id rendition, double requested);
NSString *SpliceKit_exportFlexMusicRendition(id rendition, NSURL *outputURL, BOOL wav);

#pragma GCC visibility pop

#endif
