//
//  SpliceKitStabilizationInternal.h
//  Private inputs and outputs for subject stabilization phases.
//

#ifndef SpliceKitStabilizationInternal_h
#define SpliceKitStabilizationInternal_h

#import "SpliceKitServerInternal.h"

typedef struct {
    id sequence;
    id selectedClip;
    NSURL *mediaURL;
    CMTimeRange timelineRange;
    CMTimeRange clippedRange;
    CMTime mediaOrigin;
    CMTime playhead;
    CMTime frameDuration;
} SpliceKitStabilizationClip;

typedef struct {
    NSMutableArray *frameDeltas;
    size_t imgWidth;
    size_t imgHeight;
    double refCenterX;
    double refCenterY;
    int frameCount;
} SpliceKitStabilizationTracking;

#pragma GCC visibility push(hidden)
NSDictionary *SpliceKit_getStabilizationClip(SpliceKitStabilizationClip *clip);
NSDictionary *SpliceKit_trackStabilizationSubject(const SpliceKitStabilizationClip *clip,
                                                  SpliceKitStabilizationTracking *tracking);
#pragma GCC visibility pop

#endif
