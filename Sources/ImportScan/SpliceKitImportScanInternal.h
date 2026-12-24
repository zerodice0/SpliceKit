//
//  SpliceKitImportScanInternal.h
//  Declares hook and runtime layout checks used during import scan setup.
//

#ifndef SpliceKitImportScanInternal_h
#define SpliceKitImportScanInternal_h

#import "SpliceKit.h"
#import <AVFoundation/AVFoundation.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <os/lock.h>
#import <string.h>
#import <time.h>

#pragma GCC visibility push(hidden)

// SpliceKitImportScan.m
BOOL SpliceKitImportScan_hook(Class cls, SEL selector, IMP replacement,
    IMP *original, const char *label);
BOOL SpliceKitImportScan_hasMethod(Class cls, SEL selector, const char *types);
BOOL SpliceKitImportScan_findIvar(Class cls, const char *name, const char *types, Ivar *ivar);

// SpliceKitImportScanFxPlugs.m
BOOL SpliceKitImportScan_installFailedFxPlugs(void);

#pragma GCC visibility pop

#endif
