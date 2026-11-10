#ifndef SpliceKitPluginRegistry_h
#define SpliceKitPluginRegistry_h
#import <Foundation/Foundation.h>

#ifdef __cplusplus
extern "C" {
#endif

NSDictionary * _Nullable SpliceKit_dispatchPluginRequest(
    NSDictionary * _Nonnull request, BOOL * _Nonnull handled);
NSDictionary * _Nonnull SpliceKit_wrapRPCResult(NSDictionary * _Null_unspecified result);

#ifdef __cplusplus
}
#endif

#endif
