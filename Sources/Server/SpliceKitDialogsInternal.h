//
//  SpliceKitDialogsInternal.h
//  Safe view traversal shared by dialog detection and interaction.
//

#ifndef SpliceKitDialogsInternal_h
#define SpliceKitDialogsInternal_h

#import "SpliceKitServerInternal.h"

#pragma GCC visibility push(hidden)

// SpliceKitDialogs.m
NSArray *SpliceKit_safeSubviews(NSView *view);
void SpliceKit_collectUIElements(NSView *view, NSMutableArray *buttons,
    NSMutableArray *textFields, NSMutableArray *labels,
    NSMutableArray *checkboxes, NSMutableArray *popups,
    int depth);

#pragma GCC visibility pop

#endif
