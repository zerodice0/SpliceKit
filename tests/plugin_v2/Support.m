#import "../../Sources/SpliceKit.h"
#import "../../Sources/SpliceKitPluginV2.h"
#import "../../Sources/SpliceKitSentry.h"
#import "../../Sources/SpliceKitLua.h"
#include <stdlib.h>

// Registry, general dispatch, loader, contexts, queue and transport are production.
// Full SDK/FCP initialization and unrelated native services remain unavailable.
static void Unexpected(const char *name) { fprintf(stderr, "unexpected legacy dependency: %s\n", name); abort(); }
void SpliceKit_log(NSString *format, ...) {}
NSDictionary *SpliceKit_builtinMetadataForMethod(NSString *method) { return nil; }
NSString *SpliceKit_storeHandle(id object) { Unexpected(__func__); return nil; }
id SpliceKit_resolveHandle(NSString *handle) { Unexpected(__func__); return nil; }
void SpliceKit_releaseHandle(NSString *handle) { Unexpected(__func__); }
IMP SpliceKit_swizzleMethod(Class cls, SEL selector, IMP imp) { Unexpected(__func__); return NULL; }
BOOL SpliceKit_unswizzleMethod(Class cls, SEL selector) { Unexpected(__func__); return NO; }
void SpliceKit_broadcastEvent(NSDictionary *event) { SpliceKitV2Broadcast(event); }
NSDictionary *SpliceKit_handleRequest(NSDictionary *request) { Unexpected(__func__); return nil; }
void SpliceKit_sentryCaptureException(NSException *exception, NSString *context, NSDictionary *data) { Unexpected(__func__); }
NSDictionary *SpliceKitLua_executePluginFile(NSString *path, NSString *pluginID, NSString *libDirectory) {
    Unexpected(__func__); return nil;
}
void SpliceKitLua_runAutoScripts(void) { Unexpected(__func__); }
