#ifndef SpliceKitPluginRegistry_h
#define SpliceKitPluginRegistry_h
#import "SpliceKitPluginAPI.h"
@class SpliceKitLegacyInitScope;

#ifdef __cplusplus
extern "C" {
#endif

NSDictionary * _Nullable SpliceKit_dispatchPluginRequest(
    NSDictionary * _Nonnull request, BOOL * _Nonnull handled);
NSDictionary * _Nonnull SpliceKit_wrapRPCResult(NSDictionary * _Null_unspecified result);
SpliceKitLegacyInitScope * _Nonnull SpliceKit_beginLegacyPluginInit(NSString * _Nullable imagePath);
void SpliceKit_endLegacyPluginInit(SpliceKitLegacyInitScope * _Nonnull scope, BOOL succeeded);

BOOL SpliceKit_registerOwnedPluginMethod(NSString * _Nonnull method, SpliceKitMethodHandler _Nonnull handler,
    NSDictionary * _Nullable metadata);
void SpliceKit_unregisterOwnedPluginMethod(NSString * _Nonnull method, SpliceKitMethodHandler _Nonnull handler);

#ifdef __cplusplus
}
#endif

#endif
