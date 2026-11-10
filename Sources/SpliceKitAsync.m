// Worker dispatch remains v1; subscriptions and connection identities are owned
// by SpliceKitPluginV2's transport boundary, never by an fd-valued TLS slot.
#import <Foundation/Foundation.h>
#import "SpliceKit.h"

void SpliceKit_broadcastEvent(NSDictionary *event);

static dispatch_queue_t sAsyncQueue = NULL;
static dispatch_queue_t sStateQueue = NULL;

static NSMutableDictionary<NSString *, NSDictionary *> *sInFlight = nil;

static NSString *SpliceKit_asyncNewCorrelationId(void) {
    return [[NSUUID UUID] UUIDString];
}

NSDictionary *SpliceKit_asyncDispatch(NSString *method,
                                       NSDictionary *params,
                                       NSDictionary *(^handler)(NSDictionary *)) {
    if (!sAsyncQueue) {
        // Not initialized — run synchronously rather than silently dropping.
        return handler(params);
    }
    NSString *corrId = SpliceKit_asyncNewCorrelationId();
    NSTimeInterval started = [[NSDate date] timeIntervalSince1970];

    dispatch_async(sStateQueue, ^{
        sInFlight[corrId] = @{@"method": method, @"started": @(started)};
    });

    NSDictionary *(^safeHandler)(NSDictionary *) = [handler copy];
    dispatch_async(sAsyncQueue, ^{
        NSDictionary *result = nil;
        NSString *errorMsg = nil;
        @try {
            result = safeHandler(params) ?: @{};
        } @catch (NSException *exc) {
            errorMsg = [NSString stringWithFormat:@"%@: %@", exc.name, exc.reason];
        }
        NSTimeInterval finished = [[NSDate date] timeIntervalSince1970];

        dispatch_async(sStateQueue, ^{
            [sInFlight removeObjectForKey:corrId];
        });

        // Normal RPC errors come back in the result dict as {"error": "..."}
        // — they're not ObjC exceptions. Promote those to status:error too,
        // otherwise clients consuming command.completed have to poke at the
        // nested result payload to discover the command failed.
        id resultError = nil;
        if (!errorMsg && [result isKindOfClass:[NSDictionary class]]) {
            resultError = result[@"error"];
        }

        NSMutableDictionary *evt = [NSMutableDictionary dictionary];
        evt[@"type"] = @"command.completed";
        evt[@"correlation_id"] = corrId;
        evt[@"method"] = method;
        evt[@"duration_ms"] = @((int)((finished - started) * 1000));
        if (errorMsg) {
            evt[@"status"] = @"error";
            evt[@"error"] = errorMsg;
        } else if (resultError) {
            evt[@"status"] = @"error";
            evt[@"error"] = resultError;
            // Keep the original result too so clients that want the full payload
            // (e.g. partial results alongside an error) can still access it.
            evt[@"result"] = result;
        } else {
            evt[@"status"] = @"ok";
            evt[@"result"] = result;
        }
        SpliceKit_broadcastEvent(evt);
    });

    return @{
        @"status": @"dispatched",
        @"correlation_id": corrId,
        @"method": method,
        @"started": @(started),
    };
}

static NSDictionary *SpliceKit_handleAsyncStatus(NSDictionary *params) {
    __block NSDictionary *snapshot = @{};
    dispatch_sync(sStateQueue, ^{
        snapshot = [sInFlight copy];
    });
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    NSMutableArray *ops = [NSMutableArray array];
    for (NSString *corrId in snapshot) {
        NSDictionary *info = snapshot[corrId];
        [ops addObject:@{
            @"correlation_id": corrId,
            @"method": info[@"method"] ?: @"",
            @"elapsed_ms": @((int)((now - [info[@"started"] doubleValue]) * 1000)),
        }];
    }
    return @{@"in_flight": ops, @"count": @(ops.count)};
}

static NSDictionary *SpliceKit_handleLocalEventsRequest(NSDictionary *params) {
    return @{@"error": @"events methods require an SDK transport connection"};
}

void SpliceKit_installAsync(void) {
    sAsyncQueue = dispatch_queue_create("com.splicekit.async",
        dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_CONCURRENT,
                                                 QOS_CLASS_USER_INITIATED, 0));
    sStateQueue = dispatch_queue_create("com.splicekit.async.state", DISPATCH_QUEUE_SERIAL);
    sInFlight = [NSMutableDictionary dictionary];

    SpliceKit_registerPluginMethod(@"events.subscribe",
        ^NSDictionary *(NSDictionary *params) { return SpliceKit_handleLocalEventsRequest(params); },
        @{@"safety": @"safe",
          @"summary": @"Subscribe this connection to an event pattern allowlist. Patterns: exact type, or 'prefix.*'. Default '*'.",
          @"source": @"builtin"});

    SpliceKit_registerPluginMethod(@"events.unsubscribe",
        ^NSDictionary *(NSDictionary *params) { return SpliceKit_handleLocalEventsRequest(params); },
        @{@"safety": @"safe",
          @"summary": @"Revoke this connection's subscription and discard unsent event frames.",
          @"source": @"builtin"});

    SpliceKit_registerPluginMethod(@"events.status",
        ^NSDictionary *(NSDictionary *params) { return SpliceKit_handleLocalEventsRequest(params); },
        @{@"safety": @"safe",
          @"summary": @"Report this connection's current event subscription state.",
          @"source": @"builtin"});

    SpliceKit_registerPluginMethod(@"async.status",
        ^NSDictionary *(NSDictionary *params) { return SpliceKit_handleAsyncStatus(params); },
        @{@"safety": @"safe",
          @"summary": @"List in-flight async operations with elapsed time.",
          @"source": @"builtin"});

    SpliceKit_log(@"[Async] Registered events.subscribe/unsubscribe/status and async.status");
}
