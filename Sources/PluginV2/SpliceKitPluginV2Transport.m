//
//  SpliceKitPluginV2Transport.m
//  Manages client connections, request and response framing, event subscriptions, and plugin method dispatch.
//

#import "SpliceKitPluginV2Internal.h"

extern void SpliceKit_scheduleRPCOnMain(dispatch_block_t block);

static const NSUInteger kMaxBytes = 1024 * 1024;
static const NSUInteger kMaxFrames = 256;
static const NSUInteger kMaxRequestBytes = 64 * 1024 * 1024;

NSMutableSet *sConnections;

@implementation SpliceKitFrameV2



@end

@implementation SpliceKitConnectionV2



@end

@implementation SpliceKitRequestContextV2



@end

static NSDictionary *ConnectionIdentity(SpliceKitPluginOwnerV2 *owner, SpliceKitConnectionV2 *c) {
    return @{@"runtimeGeneration": sGeneration, @"ownerId": owner.ownerId,
        @"connectionId": c.connectionId, @"connectionGeneration": c.generation};
}

static BOOL ContextLive(SpliceKitPluginOwnerV2 *owner, SpliceKitRequestContextV2 *context, NSError **error) {
    if (!OwnerValid(owner, NO)) return Fail(error, SpliceKitPluginInvalidOwnerV2, @"invalid owner");
    if (![context isKindOfClass:SpliceKitRequestContextV2.class] || context.owner != owner ||
        ![context.connection.contexts containsObject:context] || context.revoked)
        return Fail(error, SpliceKitPluginInvalidContextV2, @"invalid or revoked request context");
    if (!context.connection.live) return Fail(error, SpliceKitPluginClosedV2, @"connection closed");
    return YES;
}

NSDictionary *CopyIdentity(SpliceKitPluginOwnerV2 *owner, SpliceKitRequestContextV2 *context, NSError **error) {
    State(); Clear(error); [sLock lock];
    NSMutableDictionary *identity = nil;
    if (ContextLive(owner, context, error)) {
        identity = [ConnectionIdentity(owner, context.connection) mutableCopy];
        identity[@"requestId"] = context.requestId;
    }
    [sLock unlock]; return [identity copy];
}

static BOOL Matches(SpliceKitConnectionV2 *c, NSString *event) {
    for (NSString *pattern in c.patterns) {
        if ([pattern isEqual:@"*"] || [pattern isEqual:event] ||
            ([pattern hasSuffix:@".*"] && [event hasPrefix:[pattern substringToIndex:pattern.length - 1]])) return YES;
    }
    return NO;
}

static NSData *Frame(NSDictionary *object) {
    if (![NSJSONSerialization isValidJSONObject:object]) return nil;
    NSMutableData *line = [[NSJSONSerialization dataWithJSONObject:object options:0 error:NULL] mutableCopy];
    [line appendBytes:"\n" length:1]; return line;
}

static BOOL Saturated(SpliceKitConnectionV2 *c) {
    return c.frames.count >= kMaxFrames || c.queuedBytes >= kMaxBytes;
}

// Call with sLock held after frames were removed or the connection closed.
static void WakeQueueWaiter(SpliceKitConnectionV2 *c) {
    if (!c.queueWaiter || (c.live && (c.waiterNeedsEmpty ? c.frames.count > 0 : Saturated(c)))) return;
    dispatch_semaphore_signal(c.queueWaiter); c.queueWaiter = nil;
}

// Only the connection's reader waits, so at most one waiter exists.
static void WaitForQueue(SpliceKitConnectionV2 *c, BOOL empty) {
    dispatch_semaphore_t waiter = nil;
    [sLock lock];
    if (c.live && (empty ? c.frames.count > 0 : Saturated(c))) {
        waiter = dispatch_semaphore_create(0);
        c.queueWaiter = waiter; c.waiterNeedsEmpty = empty;
    }
    [sLock unlock];
    if (waiter) dispatch_semaphore_wait(waiter, DISPATCH_TIME_FOREVER);
}

// sLock owns queue admission, writer source suspend state, and subscription state.
// The byte limit stops further frames. One large response or completed async
// result may exceed it, so its size alone never loses it.
static BOOL Queue(SpliceKitConnectionV2 *c, NSData *bytes, NSString *subscription) {
    if (!c.live || !bytes || Saturated(c)) return NO;
    SpliceKitFrameV2 *frame = [SpliceKitFrameV2 new];
    frame.bytes = bytes; frame.subscriptionId = subscription;
    [c.frames addObject:frame]; c.queuedBytes += bytes.length;
    if (!c.writerResumed) { c.writerResumed = YES; dispatch_resume(c.writer); }
    return YES;
}

void SpliceKitV2CloseConnection(SpliceKitConnectionV2 *c) {
    if (!c) return;
    State(); [sLock lock];
    if (!c.live) { [sLock unlock]; return; }
    c.live = NO; c.patterns = nil; c.subscriptionId = nil;
    [c.frames removeAllObjects]; c.queuedBytes = 0;
    WakeQueueWaiter(c);
    NSMutableArray *callbacks = [NSMutableArray new];
    for (SpliceKitPluginOwnerV2 *owner in c.owners) {
        if (owner.installed && owner.closedHandler)
            [callbacks addObject:@{@"handler": owner.closedHandler, @"identity": ConnectionIdentity(owner, c)}];
    }
    [c.owners removeAllObjects]; [sConnections removeObject:c];
    // shutdown revokes the socket, but only the writer cancel handler closes its
    // private descriptor, after every in-flight ioQueue callback has returned.
    shutdown(c.writerFd, SHUT_RDWR);
    if (!c.writerResumed) { c.writerResumed = YES; dispatch_resume(c.writer); }
    if (!c.monitorResumed) { c.monitorResumed = YES; dispatch_resume(c.monitor); }
    dispatch_source_cancel(c.writer); dispatch_source_cancel(c.monitor);
    [sLock unlock];
    for (NSDictionary *callback in callbacks) {
        dispatch_async(dispatch_get_main_queue(), ^{
            @try { ((void (^)(NSDictionary *))callback[@"handler"])(callback[@"identity"]); }
            @catch (NSException *exception) { SpliceKit_log(@"[PluginV2] close callback exception"); }
        });
    }
}

static void Drain(SpliceKitConnectionV2 *c) {
    BOOL broken = NO;
    [sLock lock];
    // Bound each wake so a fast peer cannot monopolize the global state lock.
    for (NSUInteger i = 0; c.live && c.frames.count && i < 16; i++) {
        SpliceKitFrameV2 *frame = c.frames.firstObject;
        ssize_t n = send(c.writerFd, (const uint8_t *)frame.bytes.bytes + frame.offset,
                         frame.bytes.length - frame.offset, MSG_DONTWAIT);
        if (n < 0 && errno == EINTR) continue;
        if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) break;
        if (n <= 0) { broken = YES; break; }
        frame.offset += (NSUInteger)n;
        if (frame.offset == frame.bytes.length) {
            c.queuedBytes -= frame.bytes.length; [c.frames removeObjectAtIndex:0];
        }
    }
    if (c.live && !c.frames.count && c.writerResumed) {
        c.writerResumed = NO; dispatch_suspend(c.writer);
    }
    WakeQueueWaiter(c);
    [sLock unlock];
    if (broken) SpliceKitV2CloseConnection(c);
}

SpliceKitConnectionV2 *SpliceKitV2OpenConnection(int readerFd) {
    State();
    int fd = fcntl(readerFd, F_DUPFD_CLOEXEC, 0);
    if (fd < 0) return nil;
    int one = 1, flags = fcntl(fd, F_GETFL);
    // A dup shares O_NONBLOCK with the reader. Darwin can block a large send on
    // a blocking socket despite MSG_DONTWAIT, so the reader also uses readiness.
    if (flags < 0 || fcntl(fd, F_SETFL, flags | O_NONBLOCK) < 0 ||
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one)) < 0) {
        close(fd); return nil;
    }
    SpliceKitConnectionV2 *c = [SpliceKitConnectionV2 new];
    c.writerFd = fd; c.live = YES; c.connectionId = NSUUID.UUID.UUIDString;
    c.ioQueue = dispatch_queue_create("com.splicekit.connection.v2", DISPATCH_QUEUE_SERIAL);
    c.frames = [NSMutableArray new]; c.owners = [NSMutableSet new];
    c.contexts = [NSHashTable weakObjectsHashTable];
    [sLock lock];
    static uint64_t nextGeneration = 0;
    if (sStopping || nextGeneration == UINT64_MAX) { [sLock unlock]; close(fd); return nil; }
    c.generation = [NSString stringWithFormat:@"%llu", (unsigned long long)++nextGeneration];
    c.writer = dispatch_source_create(DISPATCH_SOURCE_TYPE_WRITE, fd, 0, c.ioQueue);
    c.monitor = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, fd, 0, c.ioQueue);
    dispatch_source_set_event_handler(c.writer, ^{ Drain(c); });
    dispatch_source_set_cancel_handler(c.writer, ^{ close(fd); c.writer = nil; });
    dispatch_source_set_event_handler(c.monitor, ^{
        BOOL closed = NO;
        [sLock lock];
        if (c.live) {
            uint8_t byte;
            ssize_t n = recv(fd, &byte, 1, MSG_PEEK | MSG_DONTWAIT);
            closed = n == 0 || (n < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR);
            // `echo … | nc` stops sending before it reads the answer. The reader
            // finds the end of input itself once the answer is out. Plugin
            // contexts must still be revoked immediately.
            if (n == 0 && (c.answering || c.frames.count) && c.owners.count == 0) closed = NO;
            // Read data is consumed only by the reader. Rearm after framing.
            if (!closed && c.monitorResumed) { c.monitorResumed = NO; dispatch_suspend(c.monitor); }
        }
        [sLock unlock];
        if (closed) SpliceKitV2CloseConnection(c);
    });
    dispatch_source_set_cancel_handler(c.monitor, ^{ c.monitor = nil; });
    [sConnections addObject:c];
    [sLock unlock]; SpliceKitV2ArmCloseMonitor(c); return c;
}

void SpliceKitV2ArmCloseMonitor(SpliceKitConnectionV2 *c) {
    State(); [sLock lock];
    if (c.live && !c.monitorResumed) { c.monitorResumed = YES; dispatch_resume(c.monitor); }
    [sLock unlock];
}

BOOL SpliceKitV2ConnectionIsLive(SpliceKitConnectionV2 *c) {
    State(); [sLock lock]; BOOL live = c.live; [sLock unlock]; return live;
}

static void SetAnswering(SpliceKitConnectionV2 *c, BOOL answering) {
    [sLock lock]; c.answering = answering; [sLock unlock];
}

void SpliceKitV2CloseAllConnections(void) {
    State(); [sLock lock]; sStopping = YES; NSArray *connections = sConnections.allObjects; [sLock unlock];
    for (SpliceKitConnectionV2 *c in connections) SpliceKitV2CloseConnection(c);
}

BOOL SpliceKitV2Reply(SpliceKitConnectionV2 *c, NSDictionary *response) {
    NSData *bytes = Frame(response);
    State(); [sLock lock]; BOOL ok = Queue(c, bytes, nil); [sLock unlock];
    if (!ok) SpliceKitV2CloseConnection(c);
    return ok;
}

// A slow client delays its own reader instead of losing the response.
static BOOL ReplyWhenReady(SpliceKitConnectionV2 *c, NSDictionary *response) {
    // A handler can return a value JSON cannot represent. Answer with an error
    // that keeps the request id, so the waiting client can match it.
    NSData *bytes = Frame(response) ?: Frame(@{@"jsonrpc": @"2.0", @"id": response[@"id"],
        @"error": @{@"code": @(-32603), @"message": @"Response serialization failed"}});
    for (;;) {
        WaitForQueue(c, NO);
        [sLock lock]; BOOL live = c.live, queued = Queue(c, bytes, nil); [sLock unlock];
        if (queued || !live) return queued;
    }
}

BOOL SpliceKitV2SubscriptionRequest(SpliceKitConnectionV2 *c, NSDictionary *request) {
    NSString *method = request[@"method"];
    if (![@[@"events.subscribe", @"events.unsubscribe", @"events.status"] containsObject:method]) return NO;
    NSDictionary *params = [request[@"params"] isKindOfClass:NSDictionary.class] ? request[@"params"] : @{};
    BOOL subscribe = [method isEqual:@"events.subscribe"], unsubscribe = [method isEqual:@"events.unsubscribe"];
    NSArray *patterns = params[@"patterns"] ?: @[@"*"];
    BOOL valid = [patterns isKindOfClass:NSArray.class] && patterns.count > 0 && patterns.count <= 256;
    if (valid) for (id pattern in patterns) if (!String(pattern)) { valid = NO; break; }
    if (subscribe && !valid) {
        SpliceKitV2Reply(c, @{@"jsonrpc": @"2.0", @"id": request[@"id"] ?: NSNull.null,
            @"error": @{@"code": @(-32602), @"message": @"nonempty string patterns required"}});
        return YES;
    }
    State(); [sLock lock];
    NSString *subscription = subscribe ? NSUUID.UUID.UUIDString : c.subscriptionId;
    NSMutableDictionary *result = [@{@"connectionId": c.connectionId,
        @"connectionGeneration": c.generation} mutableCopy];
    if (subscribe) {
        result[@"status"] = @"subscribed"; result[@"patterns"] = [[NSOrderedSet orderedSetWithArray:patterns] array];
        result[@"subscriptionId"] = subscription;
    } else if (unsubscribe) result[@"status"] = @"unsubscribed";
    else {
        result[@"subscribed"] = @(c.subscriptionId != nil);
        result[@"patterns"] = c.patterns ?: @[];
        if (subscription) result[@"subscriptionId"] = subscription;
    }
    if (subscribe || unsubscribe) {
        c.patterns = nil; c.subscriptionId = nil;
        // Keep a partially sent frame intact. Every other subscription frame is
        // still unadmitted and may be discarded before the following ACK.
        for (SpliceKitFrameV2 *frame in [c.frames copy]) {
            if (frame.subscriptionId && frame.offset == 0) {
                c.queuedBytes -= frame.bytes.length; [c.frames removeObjectIdenticalTo:frame];
            }
        }
    }
    NSData *ack = Frame(@{@"jsonrpc": @"2.0", @"id": request[@"id"] ?: NSNull.null, @"result": result});
    BOOL ok = Queue(c, ack, nil);
    if (ok && subscribe) { c.patterns = result[@"patterns"]; c.subscriptionId = subscription; }
    [sLock unlock];
    if (!ok) SpliceKitV2CloseConnection(c);
    return YES;
}

SpliceKitEventEnqueueResultV2 EnqueueEvent(SpliceKitPluginOwnerV2 *owner,
    SpliceKitRequestContextV2 *context, NSString *name, NSDictionary *payload, NSError **error) {
    Clear(error); State();
    if (!String(name) || ![payload isKindOfClass:NSDictionary.class]) {
        Fail(error, SpliceKitPluginInvalidArgumentV2, @"event name and dictionary required");
        return SpliceKitEventInvalidContextV2;
    }
    NSData *bytes = Frame(@{@"jsonrpc": @"2.0", @"method": @"event", @"params": @{@"type": name, @"data": payload}});
    if (!bytes || bytes.length > kMaxBytes) {
        Fail(error, SpliceKitPluginInvalidArgumentV2, @"invalid or oversized event frame");
        return SpliceKitEventInvalidContextV2;
    }
    [sLock lock];
    SpliceKitEventEnqueueResultV2 result;
    NSError *validation = nil;
    if (!ContextLive(owner, context, &validation)) {
        if (error) *error = validation;
        result = validation.code == SpliceKitPluginClosedV2 ?
            SpliceKitEventConnectionClosedV2 : SpliceKitEventInvalidContextV2;
    }
    else if (!context.admitted) {
        Fail(error, SpliceKitPluginInvalidContextV2, @"request not admitted"); result = SpliceKitEventInvalidContextV2;
    } else if (!Matches(context.connection, name)) {
        Fail(error, SpliceKitPluginNotSubscribedV2, @"event not subscribed"); result = SpliceKitEventNotSubscribedV2;
    } else if (!Queue(context.connection, bytes, context.connection.subscriptionId)) {
        Fail(error, SpliceKitPluginQueueFullV2, @"connection event queue full"); result = SpliceKitEventQueueFullV2;
    } else result = SpliceKitEventEnqueuedV2;
    [sLock unlock]; return result;
}

void SpliceKitV2Broadcast(NSDictionary *event) {
    NSString *type = event[@"type"];
    if (!String(type)) return;
    NSData *bytes = Frame(@{@"jsonrpc": @"2.0", @"method": @"event", @"params": event});
    if (!bytes) return;
    State(); [sLock lock];
    for (SpliceKitConnectionV2 *c in sConnections)
        if (Matches(c, type)) Queue(c, bytes, c.subscriptionId);
    [sLock unlock];
}

NSDictionary *SpliceKitV2DispatchMethod(SpliceKitConnectionV2 *c, NSString *method,
                                       NSDictionary *params, NSTimeInterval timeout, BOOL *handled) {
    State(); [sLock lock]; NSDictionary *registration = sMethods[method];
    if (handled) *handled = registration != nil;
    if (!registration) { [sLock unlock]; return nil; }
    NSError *error = nil;
    SpliceKitPluginOwnerV2 *owner = registration[@"owner"];
    if (!c.live || !OwnerValid(owner, NO) || !isfinite(timeout) || timeout <= 0) {
        [sLock unlock]; Fail(&error, SpliceKitPluginInvalidContextV2, @"live transport context required");
        return SpliceKitV2RPCError(error);
    }
    SpliceKitRequestContextV2 *context = [SpliceKitRequestContextV2 new];
    context.owner = owner; context.connection = c; context.requestId = NSUUID.UUID.UUIDString;
    [c.contexts addObject:context]; [c.owners addObject:owner];
    [sLock unlock];
    dispatch_semaphore_t completion = dispatch_semaphore_create(0);
    __block NSDictionary *result = nil;
    dispatch_block_t invoke = ^{
        @try {
            [sLock lock];
            BOOL admitted = ContextLive(owner, context, NULL);
            if (admitted) context.admitted = YES;
            [sLock unlock];
            if (!admitted) {
                NSError *failure = nil; Fail(&failure, SpliceKitPluginInvalidContextV2, @"main admission revoked");
                result = SpliceKitV2RPCError(failure);
            } else {
                SpliceKitRequestHandlerV2 handler = registration[@"handler"];
                NSDictionary *value = handler(params, context);
                if ([value isKindOfClass:NSDictionary.class]) {
                    id failure = value[@"error"];
                    result = failure ? @{@"error": [failure isKindOfClass:NSDictionary.class] ? failure :
                        @{@"code": @(-32000), @"message": [failure description]}} : @{@"result": value};
                }
                if (!result) {
                    [sLock lock]; context.revoked = YES; [sLock unlock];
                    NSError *failure = nil; Fail(&failure, SpliceKitPluginInvalidArgumentV2, @"handler must return a dictionary");
                    result = SpliceKitV2RPCError(failure);
                }
            }
        } @catch (NSException *exception) {
            [sLock lock]; context.revoked = YES; [sLock unlock];
            NSError *failure = nil; Fail(&failure, SpliceKitPluginExceptionV2, @"request handler exception");
            result = SpliceKitV2RPCError(failure);
        } @finally {
            [sLock lock]; context.finished = YES; [sLock unlock];
            dispatch_semaphore_signal(completion);
        }
    };
    if (NSThread.isMainThread) invoke();
    else {
        SpliceKit_scheduleRPCOnMain(invoke);
        int64_t nanoseconds = (int64_t)MIN(timeout * NSEC_PER_SEC, (double)INT64_MAX);
        if (dispatch_semaphore_wait(completion, dispatch_time(DISPATCH_TIME_NOW, nanoseconds)) != 0) {
            [sLock lock];
            BOOL finished = context.finished;
            if (!finished) context.revoked = YES;
            BOOL admitted = context.admitted;
            [sLock unlock];
            if (!finished) {
                Fail(&error, SpliceKitPluginTimeoutV2, admitted ? @"main timeout; mayStillExecute" : @"queued main request revoked");
                return SpliceKitV2RPCError(error);
            }
        }
    }
    return result;
}

typedef struct {
    char buffer[16 * 1024];
    size_t offset;
    size_t end;
} LineReader;

// Returns one line without its newline, or nil at the end of input. An
// unterminated line is never returned, because the request may be truncated.
// Most requests fit in the buffer and are not copied; the result is then valid
// until the next call. Only longer requests allocate memory.
static NSData *ReadLine(SpliceKitConnectionV2 *c, int fd, LineReader *reader, BOOL *tooLong) {
    NSMutableData *partial = nil;
    for (;;) {
        char *start = reader->buffer + reader->offset;
        size_t available = reader->end - reader->offset;
        char *newline = memchr(start, '\n', available);
        size_t count = newline ? (size_t)(newline - start) : available;
        if (count > kMaxRequestBytes - partial.length) { *tooLong = YES; return nil; }
        reader->offset += count + (newline != NULL);
        if (newline && !partial) return [NSData dataWithBytesNoCopy:start length:count freeWhenDone:NO];
        if (count) {
            if (!partial) partial = [NSMutableData new];
            [partial appendBytes:start length:count];
        }
        if (newline) return partial;
        for (;;) {
            // Set before consuming input: once the socket is empty, the close
            // monitor can see the end of input before this thread continues.
            SetAnswering(c, YES);
            ssize_t n = recv(fd, reader->buffer, sizeof(reader->buffer), 0);
            if (n > 0) { reader->offset = 0; reader->end = (size_t)n; break; }
            if (n == 0) return nil;
            if (errno == EINTR) continue;
            if (errno != EAGAIN && errno != EWOULDBLOCK) return nil;
            SetAnswering(c, NO);
            struct pollfd ready = {.fd = fd, .events = POLLIN};
            if (poll(&ready, 1, -1) < 0 && errno != EINTR) return nil;
        }
    }
}

void SpliceKitV2ServeClientFd(int fd, NSDictionary *(^fallback)(NSDictionary *)) {
    SpliceKitConnectionV2 *c = SpliceKitV2OpenConnection(fd);
    if (!c) { close(fd); return; }
    CFAbsoluteTime connectedAt = CFAbsoluteTimeGetCurrent();
    NSUInteger requestCount = 0;
    NSString *firstMethod = nil, *lastMethod = nil;
    @try {
        LineReader reader = {0};
        while (SpliceKitV2ConnectionIsLive(c)) {
            @autoreleasepool {
                BOOL tooLong = NO;
                NSData *data = ReadLine(c, fd, &reader, &tooLong);
                if (tooLong) {
                    ReplyWhenReady(c, @{@"jsonrpc": @"2.0", @"id": NSNull.null,
                        @"error": @{@"code": @(-32700), @"message": @"Request line exceeds 64 MiB"}});
                }
                if (!data) break;
                SpliceKitV2ArmCloseMonitor(c);
                id parsed = data.length && !memchr(data.bytes, '\0', data.length)
                    ? [NSJSONSerialization JSONObjectWithData:data options:NSJSONReadingFragmentsAllowed error:NULL] : nil;
                NSDictionary *request = [parsed isKindOfClass:NSDictionary.class] ? parsed : nil;
                NSString *method = [request[@"method"] isKindOfClass:NSString.class] ? request[@"method"] : nil;
                NSDictionary *params = [request[@"params"] isKindOfClass:NSDictionary.class] ? request[@"params"] : @{};
                if (method.length) {
                    requestCount++;
                    if (!firstMethod) firstMethod = method;
                    lastMethod = method;
                }
                NSMutableDictionary *response = [@{@"jsonrpc": @"2.0", @"id": request[@"id"] ?: NSNull.null} mutableCopy];
                @try {
                    if (!parsed) {
                        response[@"error"] = @{@"code": @(-32700), @"message": @"Parse error"};
                    } else if (!request || !method) {
                        response[@"error"] = @{@"code": @(-32600), @"message":
                            request ? @"Invalid Request: method required" : @"Invalid Request: object required"};
                    } else {
                        WaitForQueue(c, NO);
                        if (SpliceKitV2SubscriptionRequest(c, request)) continue;
                        BOOL handled = NO;
                        NSDictionary *value;
                        if ([method isEqual:@"debug.loadPlugin"] &&
                            (params[@"mode"] || [params[@"action"] isEqual:@"status"])) {
                            // Explicit v2 loader requests never enter the legacy
                            // FCP prelude or allocate a plugin request context.
                            NSDictionary *loader = SpliceKitV2DebugLoad(params);
                            value = loader[@"error"] ? loader : @{@"result": loader};
                            handled = YES;
                        } else value = SpliceKitV2DispatchMethod(c, method, params, 20.0, &handled);
                        if (!handled) value = fallback(request);
                        if (value[@"error"]) response[@"error"] = value[@"error"];
                        else response[@"result"] = value[@"result"] ?: NSNull.null;
                    }
                } @catch (NSException *exception) {
                    SpliceKit_log(@"Exception handling request: %@ - %@", exception.name, exception.reason);
                    SpliceKit_sentryCaptureException(exception, @"runtime.rpc.exception",
                        @{@"method": method ?: @"<unknown>", @"params": params});
                    response[@"error"] = @{@"code": @(-32000), @"message":
                        [NSString stringWithFormat:@"Internal error: %@", exception.reason]};
                }
                if (!ReplyWhenReady(c, response)) break;
            }
        }
        WaitForQueue(c, YES);
    } @finally {
        SpliceKitV2CloseConnection(c);
        close(fd);
    }
    if (requestCount) {
        SpliceKit_log(@"Client session ended (requests=%lu first=%@ last=%@ duration=%.2fs)",
                      (unsigned long)requestCount, firstMethod, lastMethod, CFAbsoluteTimeGetCurrent() - connectedAt);
    }
}
