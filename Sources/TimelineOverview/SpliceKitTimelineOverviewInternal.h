//
//  SpliceKitTimelineOverviewInternal.h
//  Private view interface, geometry, and sequence helpers for the timeline overview.
//

#ifndef SpliceKitTimelineOverviewInternal_h
#define SpliceKitTimelineOverviewInternal_h

#import "SpliceKit.h"
#import <AppKit/AppKit.h>
#import <QuartzCore/QuartzCore.h>
#import <CoreMedia/CoreMedia.h>
#import <objc/runtime.h>
#import <objc/message.h>
#include <dlfcn.h>

#if defined(__x86_64__)
#define OV_STRET objc_msgSend_stret
#else
#define OV_STRET objc_msgSend
#endif

typedef struct __attribute__((aligned(8))) {
    int64_t value;
    int32_t timescale;
    uint32_t flags;
    int64_t epoch;
} OV_CMTime;

typedef struct { OV_CMTime start; OV_CMTime duration; } OV_CMTimeRange;

static const CGFloat kOverviewBarHeight = 40.0;

#pragma mark - Overview View
@interface SpliceKitTimelineOverviewView : NSView
@property (nonatomic, strong) NSImage *cachedImage;
@property (nonatomic) CGSize cachedImageBackingSize;
@property (nonatomic, strong) NSDate *cachedAt;
@property (nonatomic, assign) NSUInteger cachedCollectionHash;  // sequence handle hash
@property (nonatomic, assign) double cachedDuration;

// Linked timeline refs — used to draw the visible-region rectangle overlay
@property (nonatomic, weak) NSView *fcpTimelineView;   // FFProTimelineView
@property (nonatomic, weak) NSClipView *fcpClipView;   // scroll clip wrapping the timeline

// Playhead redraw — CADisplayLink matches the display's refresh rate (60Hz
// on most displays, 120Hz on ProMotion). Only runs while FCP is playing.
@property (nonatomic, strong) CADisplayLink *displayLink;
@property (nonatomic, assign) BOOL playing;

+ (instancetype)shared;
- (void)startDisplayLink;
- (void)stopDisplayLink;
@end

@interface SpliceKitTimelineOverviewView (Rendering)
- (void)invalidateImageCache;
- (void)scheduleInitialRerender;
- (void)rerenderIfNeeded;
@end

#pragma GCC visibility push(hidden)

// SpliceKitTimelineOverviewInstall.m
id OV_currentCollection(void);
double OV_sequenceDurationSeconds(void);
double OV_playheadSeconds(void);
int32_t OV_sequenceTimescale(void);

#pragma GCC visibility pop

#endif
