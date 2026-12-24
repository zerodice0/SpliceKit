//
//  SpliceKitVisionPro.m
//  Manages live Vision Pro preview via ImmersiveVideoToolbox.framework.
//  
//  IVT ships as a binary-only, Swift-native framework inside Apple Immersive
//  Video Utility. Its core session types (IVTSession, IVTMppRemotePreviewSession,
//  VideoFrame) extend NSObject and expose @objc-bridged selectors for every
//  method we need. We dlopen IVT from AIVU's embedded framework path, look up
//  the Swift classes with `_TtC21ImmersiveVideoToolbox<ClassName>` mangling,
//  and drive them through objc_msgSend — no Swift compiler involved.
//  
//  Discovery is Bonjour (`_ivtpreviewclient._tcp`); frames are stereoscopic
//  CVPixelBuffer pairs wrapped as VideoFrame and pushed into the session. A
//  GCD timer polls `availableClientNames` / `activeClientNames` /
//  `isStreaming` and broadcasts a change notification so the UI and MCP layer
//  can stay in sync without wiring up Combine observers through the bridge.
//

#import "SpliceKitVisionProInternal.h"
#import <dlfcn.h>
#import <objc/runtime.h>

NSString * const SpliceKitVisionProStateDidChangeNotification =
    @"SpliceKitVisionProStateDidChangeNotification";

#pragma mark - Swift class mangling

// Swift class names when accessed from the ObjC runtime follow `_TtC<N><ModuleName><M><ClassName>`
// where N = length of module name, M = length of class name.
// Module "ImmersiveVideoToolbox" has length 21.
static NSString *const kClsSession             = @"_TtC21ImmersiveVideoToolbox26IVTMppRemotePreviewSession";
static NSString *const kClsIVTSession          = @"_TtC21ImmersiveVideoToolbox10IVTSession";
static NSString *const kClsVideoFrame          = @"_TtC21ImmersiveVideoToolbox10VideoFrame";

// Default number of clients the Mpp session will accept. The Swift init uses
// this as an upper bound — 0 silently rejects every headset that tries to
// connect. 4 is generous for a directing-room workflow without being wasteful.
static const NSInteger kSKVPDefaultMaxClients = 4;

@implementation SpliceKitVisionPro

+ (instancetype)shared {
    static SpliceKitVisionPro *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ instance = [[self alloc] init]; });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (!self) return nil;
    _stateRefreshInterval = 0.5;
    _lastAvailable = @[];
    _lastActive = @[];
    _pollQueue = dispatch_queue_create("com.splicekit.visionpro.poll", DISPATCH_QUEUE_SERIAL);
    return self;
}

- (NSString * _Nullable)ivtPath {
    return self.resolvedIvtPath;
}

#pragma mark - dlopen

// Candidate locations, in priority order. We prefer AIVU's bundle because
// that's the only officially-supported path today. Users can symlink IVT
// elsewhere if they want to skip AIVU.
static NSArray<NSString *> *IVTCandidatePaths(void) {
    return @[
        @"/Applications/Apple Immersive Video Utility.app/Contents/Frameworks/ImmersiveVideoToolbox.framework/Versions/A/ImmersiveVideoToolbox",
        @"/Applications/Apple Immersive Video Utility.app/Contents/Frameworks/ImmersiveVideoToolbox.framework/ImmersiveVideoToolbox",
        @"/Library/Frameworks/ImmersiveVideoToolbox.framework/Versions/A/ImmersiveVideoToolbox",
        [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Frameworks/ImmersiveVideoToolbox.framework/Versions/A/ImmersiveVideoToolbox"],
    ];
}

- (BOOL)loadIVTIfNeededWithError:(NSError **)error {
    if (_ivtHandle && _sessionClass && _ivtSessionClass && _videoFrameClass) return YES;

    NSString *resolved = nil;
    for (NSString *candidate in IVTCandidatePaths()) {
        if ([[NSFileManager defaultManager] fileExistsAtPath:candidate]) {
            resolved = candidate;
            break;
        }
    }
    if (!resolved) {
        if (error) {
            *error = [NSError errorWithDomain:@"SpliceKitVisionPro" code:-1
                                     userInfo:@{NSLocalizedDescriptionKey: @"ImmersiveVideoToolbox.framework not found. Install Apple Immersive Video Utility from the Mac App Store."}];
        }
        return NO;
    }

    // RTLD_NOLOAD first — if FCP itself already pulled it in (Helium weak-links it),
    // reuse the existing image. Otherwise load fresh.
    void *h = dlopen(resolved.fileSystemRepresentation, RTLD_NOW | RTLD_GLOBAL | RTLD_NOLOAD);
    if (!h) h = dlopen(resolved.fileSystemRepresentation, RTLD_NOW | RTLD_GLOBAL);
    if (!h) {
        NSString *err = @(dlerror() ?: "dlopen failed");
        if (error) {
            *error = [NSError errorWithDomain:@"SpliceKitVisionPro" code:-2
                                     userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"dlopen %@: %@", resolved, err]}];
        }
        return NO;
    }

    _ivtHandle = h;
    _resolvedIvtPath = [resolved copy];

    _sessionClass    = NSClassFromString(kClsSession);
    _ivtSessionClass = NSClassFromString(kClsIVTSession);
    _videoFrameClass = NSClassFromString(kClsVideoFrame);

    if (!_sessionClass || !_ivtSessionClass || !_videoFrameClass) {
        if (error) {
            *error = [NSError errorWithDomain:@"SpliceKitVisionPro" code:-3
                                     userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"IVT loaded but class lookup failed (session=%p ivt=%p frame=%p)",
                                                                             (void *)_sessionClass, (void *)_ivtSessionClass, (void *)_videoFrameClass]}];
        }
        return NO;
    }
    return YES;
}

- (BOOL)ivtAvailable {
    for (NSString *candidate in IVTCandidatePaths()) {
        if ([[NSFileManager defaultManager] fileExistsAtPath:candidate]) return YES;
    }
    return NO;
}

#pragma mark - Lifecycle
- (BOOL)startWithDisplayName:(NSString *)displayName error:(NSError **)error {
    if (self.session) return YES;
    if (![self loadIVTIfNeededWithError:error]) return NO;

    NSString *name = displayName.length > 0 ? displayName : @"SpliceKit";
    SEL initSel = @selector(initWithDisplayName:maxNumberOfClients:);

    // Must use a single variable for alloc + init: ARC sees the reassignment
    // and balances retains. Two separate strong locals (alloced/session) would
    // each claim +1 on the same object, double-releasing at scope exit.
    id session = [_sessionClass alloc];
    if (!session) {
        if (error) *error = [NSError errorWithDomain:@"SpliceKitVisionPro" code:-4
                                            userInfo:@{NSLocalizedDescriptionKey: @"Failed to alloc IVTMppRemotePreviewSession"}];
        return NO;
    }
    session = ((MsgSend_init_id_long)objc_msgSend)(session, initSel, name, kSKVPDefaultMaxClients);
    if (!session) {
        self.lastErrorMessage = @"IVTMppRemotePreviewSession init returned nil";
        if (error) *error = [NSError errorWithDomain:@"SpliceKitVisionPro" code:-5
                                            userInfo:@{NSLocalizedDescriptionKey: self.lastErrorMessage}];
        return NO;
    }

    // Build a fresh IVTSession so we have a place to pin static metadata + cameras.
    id ivt = [[_ivtSessionClass alloc] init];
    if (!ivt) {
        if (error) *error = [NSError errorWithDomain:@"SpliceKitVisionPro" code:-6
                                            userInfo:@{NSLocalizedDescriptionKey: @"IVTSession init returned nil"}];
        return NO;
    }
    ((MsgSend_void_id)objc_msgSend)(session, @selector(setIvtSession:), ivt);

    // Kick off Bonjour discovery.
    ((MsgSend_void)objc_msgSend)(session, @selector(start));

    self.session = session;
    self.ivtSession = ivt;
    self.displayName = name;
    self.lastErrorMessage = nil;

    [self startPollTimer];
    [self broadcastStateChange];
    return YES;
}

- (void)stop {
    // Take a local strong ref so the session object can't go away mid-stop.
    id session = self.session;
    [self cancelPollSource];
    if (session) {
        ((MsgSend_void)objc_msgSend)(session, @selector(stop));
    }
    self.session = nil;
    self.ivtSession = nil;
    self.lastActive = @[];
    self.lastAvailable = @[];
    self.lastIsStreaming = NO;
    [self broadcastStateChange];
}

- (void)cancelPollSource {
    if (self.pollSource) {
        dispatch_source_cancel(self.pollSource);
        self.pollSource = nil;
    }
}

- (BOOL)isRunning { return self.session != nil; }

- (BOOL)isStreaming { return self.lastIsStreaming; }

#pragma mark - Client queries
- (NSArray<NSString *> *)fetchNamesWithSelector:(SEL)sel {
    id session = self.session;  // hoist, see pollTick for rationale
    if (!session) return @[];
    id result = ((MsgSend_id_void)objc_msgSend)(session, sel);
    if ([result isKindOfClass:[NSArray class]]) return result;
    return @[];
}

- (NSArray<NSString *> *)availableClientNames {
    return [self fetchNamesWithSelector:@selector(availableClientNames)];
}

- (NSArray<NSString *> *)activeClientNames {
    return [self fetchNamesWithSelector:@selector(activeClientNames)];
}

#pragma mark - Connect / Disconnect
- (BOOL)addClientWithHostName:(NSString *)hostName error:(NSError **)error {
    id session = self.session;
    if (!session) { [self fillStartError:error]; return NO; }
    id nsError = nil;
    BOOL ok = ((MsgSend_bool_id_idp)objc_msgSend)(session,
                                                  @selector(addClientWithDestinationHostName:error:),
                                                  hostName, &nsError) != 0;
    if (!ok) {
        NSString *msg = [nsError isKindOfClass:[NSError class]] ? [(NSError *)nsError localizedDescription]
                                                                : [NSString stringWithFormat:@"addClient(host=%@) failed", hostName];
        self.lastErrorMessage = msg;
        if (error) {
            *error = [nsError isKindOfClass:[NSError class]] ? (NSError *)nsError
                  : [NSError errorWithDomain:@"SpliceKitVisionPro" code:-10
                                    userInfo:@{NSLocalizedDescriptionKey: msg}];
        }
    }
    return ok;
}

- (BOOL)addClientWithIpAddress:(NSString *)ipAddress error:(NSError **)error {
    // IVT only exposes `addClientWithDestinationHostName:error:` to ObjC;
    // it accepts dotted-quad IPs just fine since NWEndpoint resolves either form.
    return [self addClientWithHostName:ipAddress error:error];
}

- (void)removeClientWithHostName:(NSString *)hostName {
    id session = self.session;
    if (!session) return;
    ((MsgSend_void_id)objc_msgSend)(session, @selector(removeClientWithDestinationHostName:), hostName);
}

- (void)removeClientWithIpAddress:(NSString *)ipAddress {
    id session = self.session;
    if (!session) return;
    ((MsgSend_void_id)objc_msgSend)(session, @selector(removeClientWithDestinationIpAddress:), ipAddress);
}

#pragma mark - State polling + snapshots
- (void)setStateRefreshInterval:(NSTimeInterval)interval {
    _stateRefreshInterval = MAX(0.1, interval);
    if (self.pollSource) [self startPollTimer];  // restart with new interval
}

- (void)startPollTimer {
    // Use a GCD dispatch source instead of NSTimer so we're thread-agnostic
    // and cancellation is race-safe. The poll queue is a serial GCD queue
    // dedicated to this instance — cancellation is synchronous with respect
    // to the queue, so pollTick can't straddle a stop().
    [self cancelPollSource];
    dispatch_source_t src = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, self.pollQueue);
    uint64_t intervalNsec = (uint64_t)(self.stateRefreshInterval * NSEC_PER_SEC);
    dispatch_source_set_timer(src,
                              dispatch_time(DISPATCH_TIME_NOW, intervalNsec),
                              intervalNsec,
                              intervalNsec / 4);
    __weak typeof(self) weakSelf = self;
    dispatch_source_set_event_handler(src, ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        [strongSelf pollTick];
    });
    self.pollSource = src;
    dispatch_resume(src);
}

- (void)pollTick {
    // Hoist the session ivar into a single strong local so it can't be torn
    // down by another queue mid-tick. This is the fix for a UAF we saw:
    // repeated `self.session` reads during the tick could race with `stop`
    // and end up calling objc_msgSend on a freed object.
    id session = self.session;
    if (!session) return;

    BOOL streaming = ((MsgSend_BOOL_void)objc_msgSend)(session, @selector(isStreaming));
    NSArray *avail = ((MsgSend_id_void)objc_msgSend)(session, @selector(availableClientNames));
    NSArray *active = ((MsgSend_id_void)objc_msgSend)(session, @selector(activeClientNames));
    if (![avail isKindOfClass:[NSArray class]]) avail = @[];
    if (![active isKindOfClass:[NSArray class]]) active = @[];

    BOOL changed = NO;
    if (streaming != self.lastIsStreaming) { self.lastIsStreaming = streaming; changed = YES; }
    if (![self.lastAvailable isEqualToArray:avail]) { self.lastAvailable = avail; changed = YES; }
    if (![self.lastActive isEqualToArray:active])   { self.lastActive = active; changed = YES; }
    if (changed) [self broadcastStateChange];
}

- (void)broadcastStateChange {
    NSDictionary *info = [self stateSnapshot];
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter]
            postNotificationName:SpliceKitVisionProStateDidChangeNotification
                          object:self
                        userInfo:info];
    });
}

- (NSDictionary<NSString *, id> *)stateSnapshot {
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    d[@"ivtAvailable"] = @(self.ivtAvailable);
    d[@"ivtPath"] = self.resolvedIvtPath ?: [NSNull null];
    d[@"isRunning"] = @(self.isRunning);
    d[@"isStreaming"] = @(self.lastIsStreaming);
    d[@"displayName"] = self.displayName ?: @"";
    d[@"availableClients"] = self.lastAvailable ?: @[];
    d[@"activeClients"] = self.lastActive ?: @[];
    d[@"currentCameraId"] = self.currentCameraId ?: @"";
    if (self.lastErrorMessage) d[@"lastError"] = self.lastErrorMessage;
    return d;
}

- (void)fillStartError:(NSError **)error {
    if (error) {
        *error = [NSError errorWithDomain:@"SpliceKitVisionPro" code:-100
                                 userInfo:@{NSLocalizedDescriptionKey: @"Vision Pro session not started. Call start first."}];
    }
}

@end
