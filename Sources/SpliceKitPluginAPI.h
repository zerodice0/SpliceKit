//
//  SpliceKitPluginAPI.h
//  SpliceKit — Public API for native plugin authors.
//
//  Native plugins export a single entry point:
//    void SpliceKitPlugin_init(SpliceKitPluginAPI *api);
//
//  The API struct provides versioned access to SpliceKit's core functions.
//  This avoids symbol conflicts between plugins and provides a stable interface
//  even if SpliceKit's internal symbols change.
//

#ifndef SpliceKitPluginAPI_h
#define SpliceKitPluginAPI_h

#import <Foundation/Foundation.h>
#import <objc/runtime.h>

// Handler block type — same type used internally by SpliceKit.
// Receives a nonnull params dictionary; invalid/missing params become {}.
typedef NSDictionary * _Null_unspecified (^SpliceKitMethodHandler)(NSDictionary * _Nonnull params);

typedef struct {
    // API version (currently 1). Check this before using any fields.
    int apiVersion;

    // Plugin identity (set by the loader before calling init)
    const char * _Null_unspecified pluginId;    // e.g. "com.example.my-plugin"
    const char * _Null_unspecified dataPath;    // writable data directory for this plugin

    // --- Method Registration ---
    // Register a JSON-RPC method. The method name will be prefixed with the plugin ID.
    // metadata: optional dict with "description", "params", "readOnly" keys.
    void (* _Null_unspecified registerMethod)(
        NSString * _Null_unspecified method, SpliceKitMethodHandler _Null_unspecified handler,
        NSDictionary * _Null_unspecified metadata);
    void (* _Null_unspecified unregisterMethod)(NSString * _Null_unspecified method);

    // --- Logging ---
    void (* _Null_unspecified log)(NSString * _Null_unspecified format, ...) NS_FORMAT_FUNCTION(1,2);

    // --- Thread Management ---
    void (* _Null_unspecified executeOnMainThread)(dispatch_block_t _Null_unspecified block);
    void (* _Null_unspecified executeOnMainThreadAsync)(dispatch_block_t _Null_unspecified block);

    // --- Event Broadcasting ---
    // Push a JSON-RPC notification to all connected clients (MCP, TCP).
    void (* _Null_unspecified broadcastEvent)(NSDictionary * _Null_unspecified event);

    // --- Object Handle System ---
    // Keep ObjC objects alive across multiple RPC calls.
    NSString * _Null_unspecified (* _Null_unspecified storeHandle)(id _Null_unspecified object);
    id _Null_unspecified (* _Null_unspecified resolveHandle)(NSString * _Null_unspecified handleId);
    void (* _Null_unspecified releaseHandle)(NSString * _Null_unspecified handleId);

    // --- Swizzling ---
    // Swap a method implementation. Returns the original IMP.
    IMP _Null_unspecified (* _Null_unspecified swizzleMethod)(
        Class _Null_unspecified cls, SEL _Null_unspecified selector, IMP _Null_unspecified newImpl);
    BOOL (* _Null_unspecified unswizzleMethod)(Class _Null_unspecified cls, SEL _Null_unspecified selector);

    // --- RPC Passthrough ---
    // Call any built-in SpliceKit JSON-RPC method.
    // request must contain "method" and optionally "params".
    NSDictionary * _Null_unspecified (* _Null_unspecified callMethod)(NSDictionary * _Null_unspecified request);
} SpliceKitPluginAPI;

// Native plugin entry point. Called once when the plugin is loaded.
// Copy the table and its strings during init; the v1 loader uses a local table.
typedef void (*SpliceKitPluginInitFunc)(SpliceKitPluginAPI * _Null_unspecified api);


// v2 is separate from the unchanged v1 table. See docs/PLUGIN_V2.md for the
// canonical wire, identity, error, queue and lifetime contract.
@class SpliceKitPluginOwnerV2;
@class SpliceKitRequestContextV2;

typedef NSDictionary * _Nonnull (^SpliceKitRequestHandlerV2)(
    NSDictionary * _Nonnull params, SpliceKitRequestContextV2 * _Nonnull context);

typedef NS_ENUM(uint32_t, SpliceKitEventEnqueueResultV2) {
    SpliceKitEventEnqueuedV2 = 0,
    SpliceKitEventInvalidContextV2 = 1,
    SpliceKitEventConnectionClosedV2 = 2,
    SpliceKitEventNotSubscribedV2 = 3,
    SpliceKitEventQueueFullV2 = 4
};

FOUNDATION_EXPORT NSString * _Nonnull const SpliceKitPluginErrorDomainV2;
typedef NS_ENUM(NSInteger, SpliceKitPluginErrorV2) {
    SpliceKitPluginInvalidArgumentV2 = 1,
    SpliceKitPluginDuplicateV2 = 2,
    SpliceKitPluginBusyV2 = 3,
    SpliceKitPluginImageErrorV2 = 4,
    SpliceKitPluginEntryErrorV2 = 5,
    SpliceKitPluginInitErrorV2 = 6,
    SpliceKitPluginInvalidOwnerV2 = 7,
    SpliceKitPluginInvalidContextV2 = 8,
    SpliceKitPluginClosedV2 = 9,
    SpliceKitPluginNotSubscribedV2 = 10,
    SpliceKitPluginQueueFullV2 = 11,
    SpliceKitPluginMethodConflictV2 = 12,
    SpliceKitPluginTimeoutV2 = 13,
    SpliceKitPluginExceptionV2 = 14,
    SpliceKitPluginProtectedV2 = 15,
    SpliceKitPluginNotInstalledV2 = 16
};

typedef struct {
    uint32_t abiVersion;
    uint32_t structSize;
    NSDictionary * _Nullable (* _Nonnull copyCapabilities)(
        SpliceKitPluginOwnerV2 * _Nonnull owner,
        NSError * _Nullable * _Nullable error) NS_RETURNS_RETAINED;
    BOOL (* _Nonnull registerMainRequestMethod)(
        SpliceKitPluginOwnerV2 * _Nonnull owner, NSString * _Nonnull fullMethodName,
        SpliceKitRequestHandlerV2 _Nonnull handler, NSDictionary * _Nonnull metadata,
        NSError * _Nullable * _Nullable error);
    NSDictionary * _Nullable (* _Nonnull copyRequestIdentity)(
        SpliceKitPluginOwnerV2 * _Nonnull owner,
        SpliceKitRequestContextV2 * _Nonnull context,
        NSError * _Nullable * _Nullable error) NS_RETURNS_RETAINED;
    SpliceKitEventEnqueueResultV2 (* _Nonnull enqueueRequestEvent)(
        SpliceKitPluginOwnerV2 * _Nonnull owner,
        SpliceKitRequestContextV2 * _Nonnull context, NSString * _Nonnull eventName,
        NSDictionary * _Nonnull payload, NSError * _Nullable * _Nullable error);
    BOOL (* _Nonnull setConnectionClosedHandler)(
        SpliceKitPluginOwnerV2 * _Nonnull owner,
        void (^ _Nonnull handler)(NSDictionary * _Nonnull connectionIdentity),
        NSError * _Nullable * _Nullable error);
} SpliceKitPluginHostV2;

typedef BOOL (*SpliceKitPluginInitFuncV2)(
    const SpliceKitPluginAPI * _Nonnull legacyAPI,
    const SpliceKitPluginHostV2 * _Nonnull hostAPI,
    SpliceKitPluginOwnerV2 * _Nonnull owner,
    NSError * _Nullable * _Nullable error);

// SDK-owned loader; +0 receipt, nil on failure. No caller-supplied pointer/proof.
FOUNDATION_EXPORT NSDictionary * _Nullable SpliceKitPluginInstallPinnedV2(
    NSString * _Nonnull imagePath, NSString * _Nonnull pluginId,
    NSString * _Nonnull dataPath, NSError * _Nullable * _Nullable error);
#endif /* SpliceKitPluginAPI_h */
