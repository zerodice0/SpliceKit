#ifndef SpliceKitPluginRegistry_h
#define SpliceKitPluginRegistry_h
#import <Foundation/Foundation.h>

@class SpliceKitPluginOwnerV2;
@class SpliceKitLegacyInitScope;

#ifdef __cplusplus
extern "C" {
#endif

NSDictionary * _Nullable SpliceKit_dispatchPluginRequest(
    NSDictionary * _Nonnull request, BOOL * _Nonnull handled);
NSDictionary * _Nonnull SpliceKit_wrapRPCResult(NSDictionary * _Null_unspecified result);
SpliceKitLegacyInitScope * _Nonnull SpliceKit_beginLegacyPluginInit(
    SpliceKitPluginOwnerV2 * _Nonnull owner);
void SpliceKit_endLegacyPluginInit(SpliceKitLegacyInitScope * _Nonnull scope, BOOL succeeded);

#ifdef __cplusplus
}
#endif

#endif
