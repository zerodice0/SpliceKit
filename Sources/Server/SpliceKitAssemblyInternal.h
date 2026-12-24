//
//  SpliceKitAssemblyInternal.h
//  Shares clip lookup and build phases for random beat assembly.
//

#ifndef SpliceKitAssemblyInternal_h
#define SpliceKitAssemblyInternal_h

#import "SpliceKitServerInternal.h"

typedef struct {
    NSArray<NSDictionary *> *clips;
    NSMapTable<id, id> *urlsByClip;
    NSMutableDictionary<NSString *, id> *firstClipByURL;
    NSUInteger nextURLIndex;
    NSTimeInterval deadline;
    BOOL stopped;
} SpliceKit_BrowserClipLookup;

typedef struct {
    NSString *sourceHandle;
    NSString *sourceProjectName;
    NSString *clipSourceProjectName;
    NSArray *clipHandles;
    NSString *eventName;
    NSString *grid;
    NSString *buildMode;
    NSString *projectName;
    NSInteger segmentMinStep;
    NSInteger segmentMaxStep;
    NSInteger maxSegments;
    long long randomSeed;
    BOOL allowClipReuse;
    BOOL includeAudio;
    BOOL targetCurrentTimeline;
    BOOL dryRun;
    NSDictionary<NSNumber *, NSNumber *> *stepWeights;
} SpliceKit_AssemblyOptions;

typedef struct {
    id timeline;
    id sequence;
    SpliceKit_CMTime frameDuration;
    NSString *sequenceName;
    NSDictionary *sourceEntry;
    id sourceItem;
    SpliceKit_CMTimeRange sourceClipRange;
    double tempo;
    double sourceDuration;
    SpliceKit_BrowserClipLookup browserLookup;
    NSString *sourceMediaURL;
    id sourceInsertObject;
    NSArray<NSNumber *> *sortedBoundaries;
    id library;
    id targetEvent;
    NSString *targetEventName;
    NSArray<NSMutableDictionary *> *clipPool;
} SpliceKit_AssemblyCandidates;

typedef struct {
    NSMutableArray<NSMutableDictionary *> *entries;
    NSUInteger assignedClipCount;
    NSUInteger gapCount;
} SpliceKit_AssemblyPlan;

#pragma GCC visibility push(hidden)

NSDictionary *SpliceKit_snapshotAssemblyCandidates(const SpliceKit_AssemblyOptions *options,
    SpliceKit_AssemblyCandidates *candidates);
NSDictionary *SpliceKit_resolveAssemblyCandidates(const SpliceKit_AssemblyOptions *options,
    SpliceKit_AssemblyCandidates *candidates);
NSDictionary *SpliceKit_planAssemblySegments(const SpliceKit_AssemblyOptions *options,
    SpliceKit_AssemblyCandidates *candidates, SpliceKit_AssemblyPlan *assemblyPlan);
NSDictionary *SpliceKit_buildAssembly(const SpliceKit_AssemblyOptions *options,
    SpliceKit_AssemblyCandidates *candidates, const SpliceKit_AssemblyPlan *assemblyPlan);

// SpliceKitAssemblyFCPXML.m
NSString *SpliceKit_escapeXMLString(NSString *value);
NSString *SpliceKit_buildRandomClipAssemblyFCPXML(NSArray<NSMutableDictionary *> *plan,
    NSString *projectName,
    NSString *eventName,
    SpliceKit_CMTime frameDuration,
    NSString *songMediaURL,
    long long totalDurationFrames,
    NSString **errorOut);

// SpliceKitAssemblyMedia.m
BOOL SpliceKit_mediaURLLooksAudioOnly(NSString *urlString);
NSArray *SpliceKit_copyBrowserClipsForEvent(id event);
// Nil on a lookup timeout; an empty string means the clip has no URL.
NSString *SpliceKit_assemblyMediaURLForClip(SpliceKit_BrowserClipLookup *lookup, id clip);
id SpliceKit_findBrowserClipMatchingMediaURL(SpliceKit_BrowserClipLookup *lookup,
    NSString *mediaURL, NSString *fallbackName);
id SpliceKit_assemblyOrganizerItem(id sourceObject);

#pragma GCC visibility pop

#endif
