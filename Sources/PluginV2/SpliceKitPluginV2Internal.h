//
//  SpliceKitPluginV2Internal.h
//  Private declarations shared by the plugin registry and transport. Both use the same runtime lock and state.
//

#ifndef SpliceKitPluginV2Internal_h
#define SpliceKitPluginV2Internal_h

#import "SpliceKitPluginV2.h"
#import "SpliceKitPluginV2Connection.h"
#import "SpliceKitPluginRegistry.h"
#import "SpliceKitPlugins.h"
#import "SpliceKit.h"
#import "SpliceKitSentry.h"
#import <CommonCrypto/CommonDigest.h>
#import <CoreFoundation/CoreFoundation.h>
#import <dlfcn.h>
#import <fcntl.h>
#import <mach-o/loader.h>
#import <mach-o/fat.h>
#import <sys/mman.h>
#import <sys/socket.h>
#import <sys/stat.h>
#import <unistd.h>
#import <libkern/OSByteOrder.h>
#import <math.h>
#import <poll.h>

extern NSDictionary *SpliceKit_handleRequest(NSDictionary *request);

@interface SpliceKitPluginOwnerV2 : NSObject
@property(nonatomic, copy) NSString *ownerId;
@property(nonatomic, copy) NSString *pluginId;
@property(nonatomic, copy) NSString *dataPath;
@property(nonatomic, copy) NSDictionary *image;
@property(nonatomic, copy) NSDictionary *provider;
@property(nonatomic) void *handle;
@property(nonatomic) BOOL installing;
@property(nonatomic) BOOL installed;
@property(nonatomic, copy) void (^closedHandler)(NSDictionary *);
@end

@interface SpliceKitFrameV2 : NSObject
@property(nonatomic, strong) NSData *bytes;
@property(nonatomic) NSUInteger offset;
@property(nonatomic, copy) NSString *subscriptionId;
@end

@interface SpliceKitConnectionV2 : NSObject
@property(nonatomic) int writerFd;
@property(nonatomic) BOOL live;
@property(nonatomic, copy) NSString *connectionId;
@property(nonatomic, copy) NSString *generation;
@property(nonatomic, strong) dispatch_queue_t ioQueue;
@property(nonatomic, strong) dispatch_source_t writer;
@property(nonatomic, strong) dispatch_source_t monitor;
@property(nonatomic) BOOL writerResumed;
@property(nonatomic) BOOL monitorResumed;
@property(nonatomic, strong) NSMutableArray<SpliceKitFrameV2 *> *frames;
@property(nonatomic) NSUInteger queuedBytes;
// Set while the reader waits for the queue to have room, or to become empty.
@property(nonatomic, strong) dispatch_semaphore_t queueWaiter;
@property(nonatomic) BOOL waiterNeedsEmpty;
// The reader may hold input it has not answered yet.
@property(nonatomic) BOOL answering;
@property(nonatomic, copy) NSArray<NSString *> *patterns;
@property(nonatomic, copy) NSString *subscriptionId;
@property(nonatomic, strong) NSMutableSet<SpliceKitPluginOwnerV2 *> *owners;
@property(nonatomic, strong) NSHashTable<SpliceKitRequestContextV2 *> *contexts;
@property(nonatomic, copy) void (^disconnectHook)(SpliceKitConnectionV2 *);
@end

@interface SpliceKitRequestContextV2 : NSObject
@property(nonatomic, strong) SpliceKitPluginOwnerV2 *owner;
@property(nonatomic, strong) SpliceKitConnectionV2 *connection;
@property(nonatomic, copy) NSString *requestId;
@property(nonatomic) BOOL revoked;
@property(nonatomic) BOOL admitted;
@property(nonatomic) BOOL finished;
@end

#pragma GCC visibility push(hidden)

// SpliceKitPluginV2.m
extern NSLock *sLock;
extern NSMutableDictionary *sMethods;
extern NSString *sGeneration;
extern BOOL sStopping;
void State(void);
BOOL Fail(NSError **error, SpliceKitPluginErrorV2 code, NSString *message);
void Clear(NSError **error);
BOOL String(id value);
BOOL OwnerValid(SpliceKitPluginOwnerV2 *owner, BOOL duringInit);
BOOL SpliceKitV2MutateLegacyRegistration(NSString *method, NSString *imagePath,
    BOOL (^mutation)(NSObject *, NSObject *, BOOL, NSString *));
NSDictionary *SpliceKit_retireLegacyImageMethods(NSString *imagePath);

// SpliceKitPluginV2Transport.m
extern NSMutableSet *sConnections;
NSDictionary *CopyIdentity(SpliceKitPluginOwnerV2 *, SpliceKitRequestContextV2 *, NSError **) NS_RETURNS_RETAINED;
SpliceKitEventEnqueueResultV2 EnqueueEvent(SpliceKitPluginOwnerV2 *, SpliceKitRequestContextV2 *, NSString *, NSDictionary *, NSError **);

#pragma GCC visibility pop

#pragma GCC visibility push(hidden)

// SpliceKitPluginV2Transport.m
BOOL ContextLive(SpliceKitPluginOwnerV2 *owner, SpliceKitRequestContextV2 *context, NSError **error);
void WaitForQueue(SpliceKitConnectionV2 *c, BOOL empty);
void SetAnswering(SpliceKitConnectionV2 *c, BOOL answering);
BOOL ReplyWhenReady(SpliceKitConnectionV2 *c, NSDictionary *response);

#pragma GCC visibility pop

#endif
