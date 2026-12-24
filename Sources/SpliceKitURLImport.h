//
//  SpliceKitURLImport.h
//  Remote URL -> local media -> Final Cut import workflow.
//

#ifndef SpliceKitURLImport_h
#define SpliceKitURLImport_h

#import <Foundation/Foundation.h>

NSDictionary *SpliceKitURLImport_start(NSDictionary *params);
NSDictionary *SpliceKitURLImport_importSync(NSDictionary *params);
NSDictionary *SpliceKitURLImport_status(NSDictionary *params);
NSDictionary *SpliceKitURLImport_cancel(NSDictionary *params);
void SpliceKitURLImport_bootstrapAtLaunchPhase(NSString *phase);
void SpliceKitURLImport_installVP9ImportHook(void);

// Cache-only lookup. A miss can enqueue preparation without blocking the caller.
NSURL *SpliceKitURLImport_CachedLocalURL(NSURL *fileURL, BOOL warmCache);

// For RPC workers that must prepare the URL before calling a native import action.
NSURL *SpliceKitURLImport_PrepareLocalURL(NSURL *fileURL, NSString **outError);

#endif /* SpliceKitURLImport_h */
