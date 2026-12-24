//
//  SpliceKitTimelinePlayheadOverlayInternal.h
//  Shares playhead observations, playback state, and display-link operations.
//

#ifndef SpliceKitTimelinePlayheadOverlayInternal_h
#define SpliceKitTimelinePlayheadOverlayInternal_h

#import "SpliceKit.h"
#import <AppKit/AppKit.h>
#import <QuartzCore/QuartzCore.h>
#import <CoreMedia/CoreMedia.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <os/lock.h>

// objc_msgSend_stret is x86-only. On arm64, struct returns use plain msgSend.
#if defined(__x86_64__)
#define PO_STRET objc_msgSend_stret
#else
#define PO_STRET objc_msgSend
#endif

// Opaque CMTime mirror — matches sizeof(CMTime) = 24 with 8-byte alignment.
typedef struct __attribute__((aligned(8))) {
    int64_t value;
    int32_t timescale;
    uint32_t flags;
    int64_t epoch;
} PO_CMTime;

#pragma GCC visibility push(hidden)

// SpliceKitTimelinePlayheadOverlay.m
extern BOOL        sOverlayInstalled;
extern __weak NSView *sPlaybackTimelineViewWeak;
extern __weak CALayer *sNativePlayheadLayerWeak;
extern NSInteger sTrackingDepth;
extern PO_CMTime  sObservedTime;
extern CFTimeInterval sObservedWall;
extern double     sObservedRate;
extern os_unfair_lock sObservedLock;
NSView *PO_currentTimelineView(void);

// SpliceKitTimelinePlayheadOverlayDisplayLink.m
extern CADisplayLink *sDisplayLink;
extern __weak id sPausedScrollingTimelineWeak;
extern BOOL      sScrollingTimelineWasPaused;
extern BOOL      sPendingCenteredScrollTakeover;
CALayer *PO_findRealPlayheadLayer(NSView *timelineView);
BOOL PO_xForTime(NSView *timelineView, PO_CMTime t, double *outX);
void PO_restoreAppleScroller(void);
void PO_snapNativePlayheadToModel(void);
BOOL PO_scrollDuringPlayback(id timelineView);
void PO_disposeDisplayLink(void);
BOOL PO_prepareDisplayLink(NSView *timelineView);
BOOL PO_startDisplayLink(NSView *timelineView);
void PO_pauseDisplayLink(void);
void PO_prepareDisplayLinkWhenTimelineReady(NSUInteger attemptsRemaining);

#pragma GCC visibility pop

#endif
