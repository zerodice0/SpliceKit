//
//  SpliceKitPluginV2TransportRequests.m
//  Reads client requests and dispatches plugin methods.
//

#import "SpliceKitPluginV2Internal.h"

extern void SpliceKit_scheduleRPCOnMain(dispatch_block_t block);

static const NSUInteger kMaxRequestBytes = 64 * 1024 * 1024;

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
                id rawId = request[@"id"];
                id requestId = SpliceKit_jsonString(rawId) ?: (id)SpliceKit_jsonNumber(rawId) ?: NSNull.null;
                if (rawId && requestId != rawId) {
                    NSMutableDictionary *normalized = [request mutableCopy];
                    normalized[@"id"] = requestId;
                    request = normalized;
                }
                NSMutableDictionary *response = [@{@"jsonrpc": @"2.0", @"id": requestId} mutableCopy];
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
                        if (!handled) {
                            value = SpliceKitV2WithRequestConnection(c, ^{ return fallback(request); });
                        }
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
