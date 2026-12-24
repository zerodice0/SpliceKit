//
//  SpliceKitInspectorInternal.h
//  Private declarations for resolving the selected inspector effect stack.
//

#ifndef SpliceKitInspectorInternal_h
#define SpliceKitInspectorInternal_h

#import "SpliceKitServerInternal.h"

BOOL SpliceKit_setChannelValue(id channel, double value);

#pragma GCC visibility push(hidden)

// SpliceKitInspector.m
id SpliceKit_getSelectedClipEffectStack(id timeline, id *outClip);
BOOL SpliceKit_inspectorContainsChannel(id root, id channel);

#pragma GCC visibility pop

#endif
