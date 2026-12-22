#import "SpliceKitPluginAPI.h"

@class SpliceKitConnectionV2;

void SpliceKitV2ServeClientFd(int readerFd, NSDictionary *(^fallback)(NSDictionary *request));
// The server owns its reader fd; this object owns an independent writer dup.
SpliceKitConnectionV2 *SpliceKitV2OpenConnection(int readerFd);
void SpliceKitV2CloseConnection(SpliceKitConnectionV2 *connection);
void SpliceKitV2CloseAllConnections(void);
void SpliceKitV2ArmCloseMonitor(SpliceKitConnectionV2 *connection);
BOOL SpliceKitV2ConnectionIsLive(SpliceKitConnectionV2 *connection);
BOOL SpliceKitV2Reply(SpliceKitConnectionV2 *connection, NSDictionary *response);
BOOL SpliceKitV2SubscriptionRequest(SpliceKitConnectionV2 *connection,
                                   NSDictionary *request);
void SpliceKitV2Broadcast(NSDictionary *event);
NSDictionary *SpliceKitV2DispatchMethod(SpliceKitConnectionV2 *connection,
    NSString *method, NSDictionary *params, NSTimeInterval timeout, BOOL *handled);
BOOL SpliceKitV2HasMethod(NSString *method);
BOOL SpliceKitV2SetLegacyMethod(NSString *method, dispatch_block_t mutation);
BOOL SpliceKitV2MutateLegacyMethod(NSString *method,
    void (^mutation)(NSObject *previousRevision, NSObject *revision, BOOL wasReserved));
BOOL SpliceKitV2RestoreLegacyMethod(NSString *method, NSObject *revision,
    NSObject *previousRevision, BOOL wasReserved, BOOL (^restore)(void));
NSDictionary *SpliceKitV2Metadata(void);

// Shared admission for every SDK loader, including legacy/debug bundles.
NSDictionary *SpliceKitV2DebugLoad(NSDictionary *params);
BOOL SpliceKitV2LoadLegacy(NSString *path, NSString *pluginId,
                         BOOL (^initialize)(void *handle), NSError **error);
BOOL SpliceKitV2PluginIsProtected(NSString *pluginId);
NSDictionary *SpliceKitV2RPCError(NSError *error);
BOOL SpliceKitV2RunLua(NSString *pluginId, BOOL (^initialize)(void));
