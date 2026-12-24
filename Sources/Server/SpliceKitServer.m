//
//  SpliceKitServer.m
//  Processes JSON-RPC requests, batches, and asynchronous calls and routes them to their handlers.
//

#import "SpliceKitServerInternal.h"
#import "SpliceKitServerRequestInternal.h"
#import "../PluginV2/SpliceKitPluginV2Connection.h"

#pragma mark - Request Dispatcher
//
// Central routing for all JSON-RPC methods. Each method name maps to a handler function.
// The method names are namespaced (system.*, timeline.*, playback.*, etc.) to keep
// things organized. Add new endpoints to their namespace group.
//
static _Thread_local BOOL *sRPCDialogChecked;

BOOL *SpliceKit_getRPCDialogCheck(void) {
    return sRPCDialogChecked;
}

BOOL *SpliceKit_swapRPCDialogCheck(BOOL *checked) {
    BOOL *previous = sRPCDialogChecked;
    sRPCDialogChecked = checked;
    return previous;
}

void SpliceKit_prepareRPCUI(void) {
    BOOL *checked = sRPCDialogChecked;
    if (checked) {
        if (*checked) return;
        *checked = YES;
    }
    @try {
        SpliceKit_installEffectDragSwizzlesNow();
        SpliceKit_autoDismissBlockingDialogs();
    } @catch (NSException *exception) {
        if (checked) *checked = NO;
        @throw;
    }
}

static NSDictionary *SpliceKit_rpcError(NSInteger code, NSString *message) {
    return @{@"error": @{@"code": @(code), @"message": message}};
}

static NSDictionary *SpliceKit_rpcWaitError(void) {
    SpliceKitRPCWaitStatus status = SpliceKit_getRPCWaitStatus();
    if (status == SpliceKitRPCWaitNotStarted) {
        return SpliceKit_rpcError(-32001, @"Main-thread dispatch timed out (20s): not started");
    }
    if (status == SpliceKitRPCWaitStillRunning) {
        return SpliceKit_rpcError(-32001, @"Main-thread dispatch timed out (20s): still running");
    }
    return nil;
}

static NSDictionary *SpliceKit_rpcExceptionError(NSException *exception, NSString *method, id params) {
    SpliceKit_log(@"Exception handling request: %@ - %@", exception.name, exception.reason);
    SpliceKit_sentryCaptureException(exception, @"runtime.rpc.exception",
                                    @{@"method": method ?: @"<unknown>", @"params": params ?: @{}});
    return SpliceKit_rpcError(-32000, [NSString stringWithFormat:@"Internal error: %@", exception.reason]);
}

static BOOL SpliceKit_rpcMethodUsesUI(NSString *method) {
    if ([method hasPrefix:@"bridge."] || [method hasPrefix:@"events."] || [method hasPrefix:@"async."]) {
        return NO;
    }
    // A read-only safety tag is not enough: timeline/viewer reads can still
    // require AppKit. Only skip the probe for known process-local operations.
    static NSSet<NSString *> *nonUIMethods;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        nonUIMethods = [NSSet setWithArray:@[
            @"system.version", @"system.getClasses", @"system.getMethods",
            @"system.getProperties", @"system.getProtocols", @"system.getSuperchain",
            @"system.getIvars", @"system.swizzle", @"object.get", @"object.release",
            @"plugin.listMethods", @"plugin.list", @"debug.getConfig",
            @"debug.listLoadedImages", @"debug.getImageSections", @"debug.getImageSymbols",
            @"debug.getNotificationNames", @"debug.dumpRuntimeMetadata",
            @"debug.threads", @"debug.breakpoint", @"urlImport.status", @"otio.toFCPXML", @"beats.detect",
        ]];
    });
    return ![nonUIMethods containsObject:method];
}

static BOOL SpliceKit_rpcMethodCanChangeUI(NSString *method) {
    if ([SpliceKit_builtinMetadataForMethod(method)[@"safety"] isEqualToString:@"safe"]) return NO;

    // These queries are not in the built-in safety catalog. Unclassified
    // actions and plugins are conservatively treated as possible UI changes.
    static NSSet<NSString *> *queryMethods;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        queryMethods = [NSSet setWithArray:@[
            @"nativeCaptions.verify", @"transitions.list", @"command.search",
            @"liveCam.status", @"immersivePreview.status", @"immersivePreview.resolveSelectedPath",
            @"dualTimeline.status", @"browser.listClips", @"mixer.getState", @"mixer.debug",
            @"viewer.capture", @"timeline.capture", @"inspector.capture", @"fcpxml.export",
            @"dialog.detect", @"viewer.getZoom", @"backgroundRender.status", @"options.get",
            @"flexmusic.listSongs", @"flexmusic.getSong", @"flexmusic.getTiming",
            @"montage.analyzeClips", @"montage.planEdit", @"sections.get", @"lua.getState",
        ]];
    });
    return ![queryMethods containsObject:method];
}

static BOOL SpliceKit_rpcWantsAsync(NSDictionary *params) {
    id flag = params[@"async"];
    return [flag respondsToSelector:@selector(boolValue)] && [flag boolValue];
}

static NSUInteger SpliceKit_rpcDecimalIndex(NSString *text) {
    if (text.length == 0) return NSNotFound;
    NSUInteger value = 0;
    for (NSUInteger i = 0; i < text.length; i++) {
        unichar digit = [text characterAtIndex:i];
        if (digit < '0' || digit > '9' || value > (NSUIntegerMax - (digit - '0')) / 10) {
            return NSNotFound;
        }
        value = value * 10 + digit - '0';
    }
    return value;
}

// Rewrite only branches that contain references. Values read from previous
// results are inserted as-is, including JSON null, numbers and containers.
static id SpliceKit_resolveBatchValue(id value, NSArray<NSDictionary *> *results,
                                      NSDictionary<NSString *, NSNumber *> *aliases,
                                      NSString **missingReference) {
    if ([value isKindOfClass:[NSString class]]) {
        NSString *text = value;
        if (![text hasPrefix:@"$"]) return value;
        if ([text hasPrefix:@"$$"]) return [text substringFromIndex:1];
        NSRange dot = [text rangeOfString:@"."];
        if (dot.location == NSNotFound ||
            [text rangeOfCharacterFromSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]].location != NSNotFound) {
            return value;
        }

        NSString *root = [text substringWithRange:NSMakeRange(1, dot.location - 1)];
        NSUInteger index = SpliceKit_rpcDecimalIndex(root);
        if (index >= results.count && aliases[root]) index = aliases[root].unsignedIntegerValue;
        id target = index < results.count ? results[index][@"result"] : nil;
        if (target) {
            NSString *path = [text substringFromIndex:NSMaxRange(dot)];
            for (NSString *segment in [path componentsSeparatedByString:@"."]) {
                if (segment.length == 0) {
                    target = nil;
                } else if ([target isKindOfClass:[NSDictionary class]]) {
                    target = target[segment];
                } else if ([target isKindOfClass:[NSArray class]]) {
                    NSUInteger position = SpliceKit_rpcDecimalIndex(segment);
                    target = position < [target count] ? target[position] : nil;
                } else {
                    target = nil;
                }
                if (!target) break;
            }
        }
        if (!target) *missingReference = text;
        return target;
    }

    if ([value isKindOfClass:[NSDictionary class]]) {
        NSDictionary *dictionary = value;
        NSMutableDictionary *resolved = nil;
        for (NSString *key in dictionary) {
            id original = dictionary[key];
            id replaced = SpliceKit_resolveBatchValue(original, results, aliases, missingReference);
            if (!replaced) return nil;
            if (replaced != original) {
                if (!resolved) resolved = [dictionary mutableCopy];
                resolved[key] = replaced;
            }
        }
        return resolved ?: value;
    }

    if ([value isKindOfClass:[NSArray class]]) {
        NSArray *array = value;
        NSMutableArray *resolved = nil;
        for (NSUInteger index = 0; index < array.count; index++) {
            id original = array[index];
            id replaced = SpliceKit_resolveBatchValue(original, results, aliases, missingReference);
            if (!replaced) return nil;
            if (replaced != original) {
                if (!resolved) resolved = [array mutableCopy];
                resolved[index] = replaced;
            }
        }
        return resolved ?: value;
    }

    return value;
}

static NSDictionary *SpliceKit_handleBatch(NSDictionary *params) {
    id calls = params[@"calls"];
    if (![calls isKindOfClass:[NSArray class]] || [calls count] > 1000) {
        return SpliceKit_rpcError(-32602, @"rpc.batch calls must be an array of at most 1000 items");
    }
    id stopFlag = params[@"stopOnError"];
    if (stopFlag && ![stopFlag isKindOfClass:[NSNumber class]]) {
        return SpliceKit_rpcError(-32602, @"rpc.batch stopOnError must be a boolean");
    }
    // Synchronous handlers may wait for AppKit callbacks. TCP calls already
    // execute on a worker; direct in-process callers must do the same.
    if ([NSThread isMainThread]) {
        return SpliceKit_rpcError(-32000, @"rpc.batch must run on a worker thread");
    }

    BOOL stopOnError = [stopFlag boolValue];
    NSMutableArray<NSDictionary *> *results = [NSMutableArray arrayWithCapacity:[calls count]];
    NSMutableDictionary<NSString *, NSNumber *> *aliases = nil;
    NSUInteger failed = 0;
    NSNumber *stoppedAt = nil;
    for (id call in calls) {
        @autoreleasepool {
            NSDictionary *entry = nil;
            NSString *method = nil;
            id rawParams = nil;
            NSString *name = nil;
            NSUInteger index = results.count;
            @try {
                if ([call isKindOfClass:[NSDictionary class]]) {
                    id rawMethod = call[@"method"];
                    if ([rawMethod isKindOfClass:[NSString class]]) method = rawMethod;
                    rawParams = call[@"params"];
                    id rawName = call[@"as"];
                    if ([rawName isKindOfClass:[NSString class]] && [rawName length] > 0) name = rawName;
                    if (!method.length || (rawParams && ![rawParams isKindOfClass:[NSDictionary class]]) ||
                        (rawName && !name)) {
                        entry = SpliceKit_rpcError(-32602, @"rpc.batch item requires method and optional object params and string as");
                    } else if ([method isEqualToString:@"rpc.batch"] || [method hasPrefix:@"events."] ||
                               SpliceKit_rpcWantsAsync(rawParams)) {
                        entry = SpliceKit_rpcError(-32602, @"rpc.batch does not support rpc.batch, events.* or async items");
                    } else {
                        NSString *missingReference = nil;
                        NSDictionary *resolved = SpliceKit_resolveBatchValue(rawParams ?: @{}, results, aliases, &missingReference);
                        if (!resolved) {
                            entry = SpliceKit_rpcError(-32602,
                                [NSString stringWithFormat:@"Unresolved batch reference: %@", missingReference]);
                        } else if (SpliceKit_rpcWantsAsync(resolved)) {
                            entry = SpliceKit_rpcError(-32602, @"rpc.batch does not support async items");
                        } else {
                            entry = SpliceKit_handleRequest(@{@"method": method, @"params": resolved});
                        }
                    }
                } else {
                    entry = SpliceKit_rpcError(-32602, @"rpc.batch item must be an object");
                }
            } @catch (NSException *exception) {
                entry = SpliceKit_rpcExceptionError(exception, method, rawParams);
            }
            [results addObject:entry];
            if (name) {
                if (!aliases) aliases = [NSMutableDictionary dictionary];
                aliases[name] = @(index);
            }
            if (entry[@"error"]) {
                failed++;
                if (stopOnError) {
                    stoppedAt = @(index);
                    break;
                }
            }
        }
    }

    NSMutableDictionary *summary = [@{@"results": results, @"completed": @(results.count), @"failed": @(failed)} mutableCopy];
    if (stoppedAt) summary[@"stoppedAt"] = stoppedAt;
    return @{@"result": summary};
}

static NSDictionary *SpliceKit_dispatchMethod(NSString *method, NSDictionary *params);
static NSDictionary *SpliceKit_runRequest(NSDictionary *request, BOOL forwardException);

static NSDictionary *SpliceKit_dispatchRequest(NSString *method, NSDictionary *params) {
    if ([method isEqualToString:@"rpc.batch"]) return SpliceKit_handleBatch(params);

    // Only the worker that actually executes an async request runs UI preflight.
    // Connection-local and introspection namespaces remain synchronous.
    if (SpliceKit_rpcWantsAsync(params) &&
        ![method hasPrefix:@"bridge."] && ![method hasPrefix:@"events."] &&
        ![method hasPrefix:@"async."] && ![method hasPrefix:@"system."]) {
        SpliceKitConnectionV2 *connection = [method isEqualToString:@"debug.breakpoint"]
            ? SpliceKitV2CurrentRequestConnection() : nil;
        NSMutableDictionary *cleanParams = [params mutableCopy];
        [cleanParams removeObjectForKey:@"async"];
        NSDictionary *dispatched = SpliceKit_asyncDispatch(method, cleanParams,
            ^NSDictionary *(NSDictionary *innerParams) {
                NSDictionary *innerReq = @{@"method": method, @"params": innerParams};
                NSDictionary *innerResult = connection ? SpliceKitV2WithRequestConnection(connection, ^{
                    return SpliceKit_runRequest(innerReq, YES);
                }) : SpliceKit_runRequest(innerReq, YES);
                // RPC wraps everything in {"result": ...} or {"error": ...};
                // unwrap for the event payload.
                if (innerResult[@"result"]) return innerResult[@"result"];
                return innerResult;
            });
        return @{@"result": dispatched};
    }

    if (!SpliceKit_rpcMethodUsesUI(method)) return SpliceKit_dispatchMethod(method, params);

    BOOL changesUI = SpliceKit_rpcMethodCanChangeUI(method);
    @try {
        SpliceKit_prepareRPCUI();
        return SpliceKit_dispatchMethod(method, params);
    } @finally {
        // Even a failing edit can have opened a sheet before the error.
        if (changesUI) *sRPCDialogChecked = NO;
    }
}

static NSDictionary *SpliceKit_dispatchMethod(NSString *method, NSDictionary *params) {
    NSDictionary *result = nil;

    if (!SpliceKit_dispatchEditingMethods(method, params, &result) &&
        !SpliceKit_dispatchPanelsMethods(method, params, &result) &&
        !SpliceKit_dispatchAutomationMethods(method, params, &result)) {
        BOOL handled = NO;
        NSDictionary *response = SpliceKit_dispatchPluginRequest(@{@"method": method, @"params": params}, &handled);
        if (handled) return response;
        // The transport calls v2 methods itself. Batches, Lua and other
        // in-process callers have no connection identity to give them.
        if (SpliceKitV2HasMethod(method)) {
            return @{@"error": @{@"code": @(-32000), @"message": @"v2 requires a new SDK transport invocation",
                @"data": @{@"domain": SpliceKitPluginErrorDomainV2, @"code": @(SpliceKitPluginInvalidContextV2)}}};
        }
        return @{@"error": @{@"code": @(-32601), @"message":
                     [NSString stringWithFormat:@"Method not found: %@", method]}};
    }

    return SpliceKit_wrapRPCResult(result);
}

static NSDictionary *SpliceKit_runRequest(NSDictionary *request, BOOL forwardException) {
    if (![request isKindOfClass:[NSDictionary class]]) {
        return SpliceKit_rpcError(-32600, @"Invalid Request: object required");
    }
    NSString *method = request[@"method"];
    if (![method isKindOfClass:[NSString class]]) {
        return SpliceKit_rpcError(-32600, @"Invalid Request: method required");
    }
    NSDictionary *waitError = SpliceKit_rpcWaitError();
    if (waitError) return waitError;

    id rawParams = request[@"params"];
    // Preserve the historical coercion of non-object params for single calls.
    NSDictionary *params = [rawParams isKindOfClass:[NSDictionary class]] ? rawParams : @{};
    BOOL dialogChecked = NO;
    BOOL *previousDialogChecked = sRPCDialogChecked;
    if (!previousDialogChecked) sRPCDialogChecked = &dialogChecked;
    SpliceKitRPCWaitStatus previousWaitStatus = SpliceKit_swapRPCWaitStatus(SpliceKitRPCWaitActive);
    @try {
        SpliceKit_sentrySetLastRPCMethod(method);
        NSDictionary *response = SpliceKit_dispatchRequest(method, params);
        NSDictionary *timeout = SpliceKit_rpcWaitError();
        if (timeout && ![response[@"error"][@"code"] isEqual:@(-32001)]) return timeout;
        return response;
    } @catch (NSException *exception) {
        NSDictionary *timeout = SpliceKit_rpcWaitError();
        if (timeout) return timeout;
        // The async worker has its own exception-to-event conversion. Other
        // callers include C callbacks and queue blocks that must not unwind.
        if (forwardException) @throw;
        return SpliceKit_rpcExceptionError(exception, method, rawParams);
    } @finally {
        SpliceKit_swapRPCWaitStatus(previousWaitStatus);
        sRPCDialogChecked = previousDialogChecked;
    }
}

NSDictionary *SpliceKit_handleRequest(NSDictionary *request) {
    return SpliceKit_runRequest(request, NO);
}
