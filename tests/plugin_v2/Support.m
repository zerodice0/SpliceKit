#import "../../Sources/SpliceKit.h"
#import "../../Sources/SpliceKitPluginV2.h"
#import "../../Sources/SpliceKitSentry.h"
#import "../../Sources/SpliceKitLua.h"
#include <stdlib.h>

// Only unrelated legacy/FCP services are substituted. The loader, pin registry,
// contexts, writer, subscriptions, transport loop and main-hop code are the
// production implementations. Any accidental legacy/private call fails loudly.
static void Unexpected(const char *name) { fprintf(stderr, "unexpected legacy dependency: %s\n", name); abort(); }
void SpliceKit_log(NSString *format, ...) {}
void SpliceKit_registerPluginMethod(NSString *method, SpliceKitMethodHandler handler, NSDictionary *metadata) { Unexpected(__func__); }
void SpliceKit_unregisterPluginMethod(NSString *method) { Unexpected(__func__); }
void SpliceKit_registerPluginManifest(NSString *pluginId, NSDictionary *manifest) { Unexpected(__func__); }
NSDictionary *SpliceKit_builtinMetadataForMethod(NSString *method) { return nil; }
NSString *SpliceKit_storeHandle(id object) { Unexpected(__func__); return nil; }
id SpliceKit_resolveHandle(NSString *handle) { Unexpected(__func__); return nil; }
void SpliceKit_releaseHandle(NSString *handle) { Unexpected(__func__); }
IMP SpliceKit_swizzleMethod(Class cls, SEL selector, IMP imp) { Unexpected(__func__); return NULL; }
BOOL SpliceKit_unswizzleMethod(Class cls, SEL selector) { Unexpected(__func__); return NO; }
void SpliceKit_broadcastEvent(NSDictionary *event) { SpliceKitV2Broadcast(event); }
NSDictionary *SpliceKit_handleRequest(NSDictionary *request) { Unexpected(__func__); return nil; }
void SpliceKit_sentryCaptureException(NSException *exception, NSString *context, NSDictionary *data) { Unexpected(__func__); }
NSDictionary *SpliceKitLua_execute(NSString *code) { Unexpected(__func__); return nil; }
NSDictionary *SpliceKitLua_executeFile(NSString *path) { Unexpected(__func__); return nil; }
