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
#import "SpliceKit.h"
#import <dlfcn.h>
#import <math.h>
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

static NSError *SKVPError(NSInteger code, NSString *message) {
    return [NSError errorWithDomain:@"SpliceKitVisionPro" code:code
                           userInfo:@{NSLocalizedDescriptionKey: message}];
}

static SEL SKVPMissingSelector(Class cls, const SEL *selectors, NSUInteger count) {
    for (NSUInteger i = 0; i < count; i++) {
        if (!class_getInstanceMethod(cls, selectors[i])) return selectors[i];
    }
    return NULL;
}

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
    if (_sessionClass) return YES;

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
    if (!_ivtHandle) _ivtHandle = dlopen(resolved.fileSystemRepresentation, RTLD_NOW | RTLD_GLOBAL | RTLD_NOLOAD);
    if (!_ivtHandle) _ivtHandle = dlopen(resolved.fileSystemRepresentation, RTLD_NOW | RTLD_GLOBAL);
    if (!_ivtHandle) {
        NSString *err = @(dlerror() ?: "dlopen failed");
        if (error) {
            *error = [NSError errorWithDomain:@"SpliceKitVisionPro" code:-2
                                     userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"dlopen %@: %@", resolved, err]}];
        }
        return NO;
    }

    self.resolvedIvtPath = resolved;

    Class sessionClass = NSClassFromString(kClsSession);
    Class ivtClass = NSClassFromString(kClsIVTSession);
    Class frameClass = NSClassFromString(kClsVideoFrame);
    if (!sessionClass || !ivtClass || !frameClass) {
        if (error) *error = SKVPError(-3, @"ImmersiveVideoToolbox is missing preview session or frame classes");
        return NO;
    }

    const SEL sessionSelectors[] = {
        @selector(initWithDisplayName:maxNumberOfClients:), @selector(setIvtSession:),
        @selector(start), @selector(stop), @selector(isStreaming),
        @selector(availableClientNames), @selector(activeClientNames),
        @selector(addClientWithDestinationHostName:error:), @selector(removeClientWithDestinationHostName:),
        @selector(currentCameraId), @selector(setCurrentCameraId:), @selector(sendAimeWithUrl:),
        @selector(pushWithVideoFrame:pts:duration:),
    };
    const SEL frameSelectors[] = {
        @selector(initWithLeftEye:rightEye:), @selector(setColorPrimaries:),
        @selector(setTransferFunction:), @selector(setYCbCrMatrixOption:),
    };
    SEL missing = SKVPMissingSelector(sessionClass, sessionSelectors, sizeof(sessionSelectors) / sizeof(SEL));
    if (!missing) missing = SKVPMissingSelector(frameClass, frameSelectors, sizeof(frameSelectors) / sizeof(SEL));
    const SEL ivtSelectors[] = {
        @selector(init), @selector(loadStaticMetadataWithAimeUrl:error:), @selector(exportStaticMetadataWithAimeUrl:error:),
    };
    if (!missing) missing = SKVPMissingSelector(ivtClass, ivtSelectors, sizeof(ivtSelectors) / sizeof(SEL));
    if (missing) {
        if (error) *error = SKVPError(-7, [NSString stringWithFormat:@"ImmersiveVideoToolbox does not implement %@", NSStringFromSelector(missing)]);
        return NO;
    }

    _videoFrameClass = frameClass;
    _ivtSessionClass = ivtClass;
    _sessionClass = sessionClass;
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
    __block BOOL success = NO;
    __block NSError *startError = nil;
    SpliceKit_executeOnMainThread(^{
        NSError *errorOnMain = nil;
        @try {
            success = [self startSessionWithDisplayName:displayName error:&errorOnMain];
        } @catch (NSException *exception) {
            errorOnMain = SKVPError(-8, exception.reason ?: @"ImmersiveVideoToolbox could not start");
        }
        if (!success) self.lastErrorMessage = errorOnMain.localizedDescription;
        startError = errorOnMain;
    });
    if (!success && error) *error = startError ?: SKVPError(-8, @"Final Cut Pro did not start the preview session");
    return success;
}

- (BOOL)startSessionWithDisplayName:(NSString *)displayName error:(NSError **)error {
    if (self.session) return YES;
    if (![self loadIVTIfNeededWithError:error]) return NO;

    NSString *name = displayName.length > 0 ? displayName : @"SpliceKit";
    SEL initSel = @selector(initWithDisplayName:maxNumberOfClients:);

    id session = ((MsgSend_init_id_long)objc_msgSend)([_sessionClass alloc], initSel, name, kSKVPDefaultMaxClients);
    if (!session) {
        if (error) *error = SKVPError(-5, @"IVTMppRemotePreviewSession init returned nil");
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
    SpliceKit_executeOnMainThread(^{
        [self cancelPollSource];
        id session = self.session;
        self.session = nil;
        self.ivtSession = nil;
        self.lastActive = @[];
        self.lastAvailable = @[];
        self.lastIsStreaming = NO;
        @try {
            ((MsgSend_void)objc_msgSend)(session, @selector(stop));
            self.lastErrorMessage = nil;
        } @catch (NSException *exception) {
            self.lastErrorMessage = exception.reason;
            @throw;
        } @finally {
            [self broadcastStateChange];
        }
    });
}

- (void)cancelPollSource {
    dispatch_source_t source = self.pollSource;
    if (source) dispatch_source_cancel(source);
    self.pollSource = nil;
}

- (BOOL)isRunning { return self.session != nil; }

- (BOOL)isStreaming { return self.lastIsStreaming; }

#pragma mark - Client queries
- (NSArray<NSString *> *)fetchNamesWithSelector:(SEL)sel {
    if (![NSThread isMainThread]) {
        __block NSArray *names = @[];
        SpliceKit_executeOnMainThread(^{ names = [self fetchNamesWithSelector:sel]; });
        return names;
    }
    id session = self.session;
    if (!session) return @[];
    id result = ((MsgSend_id_void)objc_msgSend)(session, sel);
    if (![result isKindOfClass:[NSArray class]]) return @[];
    for (id name in result) {
        if (![name isKindOfClass:[NSString class]]) {
            [NSException raise:NSInvalidArgumentException format:@"ImmersiveVideoToolbox returned an invalid client list"];
        }
    }
    return result;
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
    if (ok) {
        self.lastErrorMessage = nil;
    } else {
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
    SpliceKit_executeOnMainThread(^{
        self->_stateRefreshInterval = isfinite(interval) ? MIN(3600.0, MAX(0.1, interval)) : 0.5;
        if (self.pollSource) [self startPollTimer];
    });
}

- (void)startPollTimer {
    // Keep polling and lifecycle changes on the same thread.
    [self cancelPollSource];
    dispatch_source_t src = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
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
    id session = self.session;
    if (!session) return;

    @try {
        BOOL streaming = ((MsgSend_BOOL_void)objc_msgSend)(session, @selector(isStreaming));
        NSArray *avail = [self availableClientNames];
        NSArray *active = [self activeClientNames];

        BOOL changed = NO;
        if (streaming != self.lastIsStreaming) { self.lastIsStreaming = streaming; changed = YES; }
        if (![self.lastAvailable isEqualToArray:avail]) { self.lastAvailable = avail; changed = YES; }
        if (![self.lastActive isEqualToArray:active])   { self.lastActive = active; changed = YES; }
        if (changed) [self broadcastStateChange];
    } @catch (NSException *exception) {
        [self cancelPollSource];
        self.lastIsStreaming = NO;
        self.lastErrorMessage = exception.reason ?: @"Vision Pro preview polling failed";
        SpliceKit_log(@"[VisionPro] Polling stopped: %@", self.lastErrorMessage);
        [self broadcastStateChange];
    }
}

- (void)broadcastStateChange {
    SpliceKit_executeOnMainThreadAsync(^{
        [[NSNotificationCenter defaultCenter]
            postNotificationName:SpliceKitVisionProStateDidChangeNotification
                          object:self
                        userInfo:[self stateSnapshot]];
    });
}

- (NSDictionary<NSString *, id> *)stateSnapshot {
    if (![NSThread isMainThread]) {
        __block NSDictionary *snapshot = @{@"error": @"Final Cut Pro is busy"};
        SpliceKit_executeOnMainThread(^{ snapshot = [self stateSnapshot]; });
        return snapshot;
    }

    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    d[@"ivtAvailable"] = @(self.ivtAvailable);
    d[@"ivtPath"] = self.resolvedIvtPath ?: [NSNull null];
    d[@"isRunning"] = @(self.isRunning);
    d[@"isStreaming"] = @(self.lastIsStreaming);
    d[@"displayName"] = self.displayName ?: @"";
    d[@"availableClients"] = self.lastAvailable ?: @[];
    d[@"activeClients"] = self.lastActive ?: @[];
    NSString *cameraId = nil;
    @try {
        cameraId = self.currentCameraId;
    } @catch (NSException *exception) {
        if (!self.lastErrorMessage) self.lastErrorMessage = exception.reason;
    }
    d[@"currentCameraId"] = cameraId ?: @"";
    NSString *lastError = self.lastErrorMessage;
    if (lastError) d[@"lastError"] = lastError;
    return d;
}

- (void)fillStartError:(NSError **)error {
    if (error) {
        *error = [NSError errorWithDomain:@"SpliceKitVisionPro" code:-100
                                 userInfo:@{NSLocalizedDescriptionKey: @"Vision Pro session not started. Call start first."}];
    }
}

@end
