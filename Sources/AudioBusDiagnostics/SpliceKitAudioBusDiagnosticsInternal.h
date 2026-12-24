//
//  SpliceKitAudioBusDiagnosticsInternal.h
//  Shares descriptions of the live audio scoping graph with the event recorder.
//

#ifndef SpliceKitAudioBusDiagnosticsInternal_h
#define SpliceKitAudioBusDiagnosticsInternal_h

#import "SpliceKit.h"

#pragma GCC visibility push(hidden)

// SpliceKitAudioBusDiagnostics.m
extern BOOL sAudioBusDiagnosticsIncludeStacks;
extern BOOL sAudioBusDiagnosticsStoreHandles;

// SpliceKitAudioBusDiagnosticsGraph.m
NSString *SpliceKitAudioBusPointerString(const void *ptr);
NSDictionary *SpliceKitAudioBusDescribeScopingWindow(void *window);
NSDictionary *SpliceKitAudioBusMediatorState(NSDictionary *params);

#pragma GCC visibility pop

#endif
