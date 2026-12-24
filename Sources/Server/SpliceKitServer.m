//
//  SpliceKitServer.m
//  JSON-RPC 2.0 server on TCP 127.0.0.1:9876: accepts clients and routes each
//  method to its handler. The handlers live in the files listed in
//  SpliceKitServerInternal.h, grouped by the part of FCP they drive.
//

#import "SpliceKitServerInternal.h"

NSDictionary *SpliceKit_handleBRAWProbe(NSDictionary *params);
NSDictionary *SpliceKit_handleBRAWProviderProbe(NSDictionary *params);
NSDictionary *SpliceKit_handleBRAWAVProbe(NSDictionary *params);

#define SPLICEKIT_TCP_PORT 9876

static int sServerFd = -1;

#pragma mark - Client Events
void SpliceKit_broadcastEvent(NSDictionary *event) {
    SpliceKitV2Broadcast(event);
}

#pragma mark - Request Dispatcher
//
// Central routing for all JSON-RPC methods. Each method name maps to a handler function.
// The method names are namespaced (system.*, timeline.*, playback.*, etc.) to keep
// things organized. Adding a new endpoint means: write the handler, add it here.
//
// Yeah, this is a massive if-else chain. A static NSDictionary<NSString, handler_func_t>
// would be cleaner, but C function pointers in ObjC dictionaries are awkward and this
// works fine. The string comparisons are fast enough — we're not doing thousands per second.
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
            @"debug.threads", @"urlImport.status", @"otio.toFCPXML", @"beats.detect",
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

NSDictionary *SpliceKit_handleRequest(NSDictionary *request);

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
                               [method isEqualToString:@"debug.breakpoint"] || SpliceKit_rpcWantsAsync(rawParams)) {
                        entry = SpliceKit_rpcError(-32602, @"rpc.batch does not support rpc.batch, events.*, debug.breakpoint or async items");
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
        NSMutableDictionary *cleanParams = [params mutableCopy];
        [cleanParams removeObjectForKey:@"async"];
        NSDictionary *dispatched = SpliceKit_asyncDispatch(method, cleanParams,
            ^NSDictionary *(NSDictionary *innerParams) {
                NSDictionary *innerReq = @{@"method": method, @"params": innerParams};
                NSDictionary *innerResult = SpliceKit_runRequest(innerReq, YES);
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

    // system.* namespace
    if ([method isEqualToString:@"system.version"]) {
        result = SpliceKit_handleSystemVersion(params);
    } else if ([method isEqualToString:@"system.getClasses"]) {
        result = SpliceKit_handleSystemGetClasses(params);
    } else if ([method isEqualToString:@"system.getMethods"]) {
        result = SpliceKit_handleSystemGetMethods(params);
    } else if ([method isEqualToString:@"system.callMethod"]) {
        result = SpliceKit_handleSystemCallMethod(params);
    } else if ([method isEqualToString:@"system.swizzle"]) {
        result = SpliceKit_handleSystemSwizzle(params);
    } else if ([method isEqualToString:@"system.getProperties"]) {
        result = SpliceKit_handleSystemGetProperties(params);
    } else if ([method isEqualToString:@"system.getProtocols"]) {
        result = SpliceKit_handleSystemGetProtocols(params);
    } else if ([method isEqualToString:@"system.getSuperchain"]) {
        result = SpliceKit_handleSystemGetSuperchain(params);
    } else if ([method isEqualToString:@"system.getIvars"]) {
        result = SpliceKit_handleSystemGetIvars(params);
    } else if ([method isEqualToString:@"system.callMethodWithArgs"]) {
        result = SpliceKit_handleCallMethodWithArgs(params);
    }
    // object.* namespace
    else if ([method isEqualToString:@"object.get"]) {
        result = SpliceKit_handleObjectGet(params);
    } else if ([method isEqualToString:@"object.release"]) {
        result = SpliceKit_handleObjectRelease(params);
    } else if ([method isEqualToString:@"object.list"]) {
        result = SpliceKit_handleObjectList(params);
    } else if ([method isEqualToString:@"object.getProperty"]) {
        result = SpliceKit_handleGetProperty(params);
    } else if ([method isEqualToString:@"object.setProperty"]) {
        result = SpliceKit_handleSetProperty(params);
    }
    // timeline.* namespace
    else if ([method isEqualToString:@"timeline.action"]) {
        result = SpliceKit_handleTimelineAction(params);
    } else if ([method isEqualToString:@"timeline.directAction"]) {
        result = SpliceKit_handleDirectTimelineAction(params);
    } else if ([method isEqualToString:@"timeline.getState"]) {
        result = SpliceKit_handleTimelineGetState(params);
    } else if ([method isEqualToString:@"timeline.getDetailedState"]) {
        result = SpliceKit_handleTimelineGetDetailedState(params);
    } else if ([method isEqualToString:@"timeline.setRange"]) {
        result = SpliceKit_handleSetRange(params);
    } else if ([method isEqualToString:@"timeline.addMarkers"]) {
        result = SpliceKit_handleBatchAddMarkers(params);
    } else if ([method isEqualToString:@"timeline.batchClipEdit"]) {
        result = SpliceKit_handleBatchClipEdit(params);
    } else if ([method isEqualToString:@"timeline.bladeAtTimes"]) {
        result = SpliceKit_handleBladeAtTimes(params);
    } else if ([method isEqualToString:@"timeline.trimClipsToBeats"]) {
        result = SpliceKit_handleTrimClipsToBeats(params);
    } else if ([method isEqualToString:@"timeline.assembleRandomClipsToBeats"]) {
        result = SpliceKit_handleAssembleRandomClipsToBeats(params);
    } else if ([method isEqualToString:@"timeline.batchActions"]) {
        result = SpliceKit_handleBatchActions(params);
    } else if ([method isEqualToString:@"timeline.batchExport"]) {
        result = SpliceKit_handleBatchExport(params);
    } else if ([method isEqualToString:@"timeline.beginEdit"]) {
        result = SpliceKit_handleTimelineBeginEdit(params);
    } else if ([method isEqualToString:@"timeline.endEdit"]) {
        result = SpliceKit_handleTimelineEndEdit(params);
    }
    // spine.* namespace
    else if ([method isEqualToString:@"spine.getItems"]) {
        result = SpliceKit_handleSpineGetItems(params);
    } else if ([method isEqualToString:@"spine.reorder"]) {
        result = SpliceKit_handleSpineReorder(params);
    } else if ([method isEqualToString:@"spine.removeItemAtIndex"]) {
        result = SpliceKit_handleSpineRemoveItem(params);
    } else if ([method isEqualToString:@"spine.insertItem"]) {
        result = SpliceKit_handleSpineInsertItem(params);
    }
    // playback.* namespace
    else if ([method isEqualToString:@"playback.action"]) {
        result = SpliceKit_handlePlayback(params);
    } else if ([method isEqualToString:@"playback.seekToTime"]) {
        result = SpliceKit_handlePlaybackSeek(params);
    } else if ([method isEqualToString:@"playback.getPosition"]) {
        result = SpliceKit_handlePlaybackGetPosition(params);
    } else if ([method isEqualToString:@"playback.setRate"]) {
        result = SpliceKit_handlePlaybackSetRate(params);
    } else if ([method isEqualToString:@"playback.shuttle"]) {
        result = SpliceKit_handlePlaybackShuttle(params);
    }
    // fcpxml.* namespace
    else if ([method isEqualToString:@"fcpxml.import"]) {
        result = SpliceKit_handleFCPXMLImport(params);
    } else if ([method isEqualToString:@"fcpxml.pasteImport"]) {
        result = SpliceKit_handlePasteboardImportXML(params);
    } else if ([method isEqualToString:@"otio.toFCPXML"]) {
        result = SpliceKit_handleOTIOToFCPXML(params);
    }
    // effects.* namespace
    else if ([method isEqualToString:@"effects.list"]) {
        result = SpliceKit_handleEffectList(params);
    } else if ([method isEqualToString:@"effects.getClipEffects"]) {
        result = SpliceKit_handleGetClipEffects(params);
    }
    // transcript.* namespace
    else if ([method isEqualToString:@"transcript.open"]) {
        result = SpliceKit_handleTranscriptOpen(params);
    } else if ([method isEqualToString:@"transcript.close"]) {
        result = SpliceKit_handleTranscriptClose(params);
    } else if ([method isEqualToString:@"transcript.getState"]) {
        result = SpliceKit_handleTranscriptGetState(params);
    } else if ([method isEqualToString:@"transcript.deleteWords"]) {
        result = SpliceKit_handleTranscriptDeleteWords(params);
    } else if ([method isEqualToString:@"transcript.moveWords"]) {
        result = SpliceKit_handleTranscriptMoveWords(params);
    } else if ([method isEqualToString:@"transcript.search"]) {
        result = SpliceKit_handleTranscriptSearch(params);
    } else if ([method isEqualToString:@"transcript.deleteSilences"]) {
        result = SpliceKit_handleTranscriptDeleteSilences(params);
    } else if ([method isEqualToString:@"transcript.clear"]) {
        SpliceKit_executeOnMainThread(^{
            [[SpliceKitTranscriptPanel sharedPanel] clearTranscript];
        });
        result = @{@"status": @"ok", @"message": @"Transcript cleared from memory and disk cache."};
    } else if ([method isEqualToString:@"transcript.setSilenceThreshold"]) {
        result = SpliceKit_handleTranscriptSetSilenceThreshold(params);
    } else if ([method isEqualToString:@"transcript.setSpeaker"]) {
        result = SpliceKit_handleTranscriptSetSpeaker(params);
    } else if ([method isEqualToString:@"transcript.setEngine"]) {
        result = SpliceKit_handleTranscriptSetEngine(params);
    }
    // captions.* namespace
    else if ([method isEqualToString:@"captions.open"]) {
        result = SpliceKit_handleCaptionsOpen(params);
    } else if ([method isEqualToString:@"captions.close"]) {
        result = SpliceKit_handleCaptionsClose(params);
    } else if ([method isEqualToString:@"captions.getState"]) {
        result = SpliceKit_handleCaptionsGetState(params);
    } else if ([method isEqualToString:@"captions.getStyles"]) {
        result = SpliceKit_handleCaptionsGetStyles(params);
    } else if ([method isEqualToString:@"captions.setStyle"]) {
        result = SpliceKit_handleCaptionsSetStyle(params);
    } else if ([method isEqualToString:@"captions.setGrouping"]) {
        result = SpliceKit_handleCaptionsSetGrouping(params);
    } else if ([method isEqualToString:@"captions.generate"]) {
        result = SpliceKit_handleCaptionsGenerate(params);
    } else if ([method isEqualToString:@"captions.exportSRT"]) {
        result = SpliceKit_handleCaptionsExportSRT(params);
    } else if ([method isEqualToString:@"captions.exportTXT"]) {
        result = SpliceKit_handleCaptionsExportTXT(params);
    } else if ([method isEqualToString:@"captions.setWords"]) {
        result = SpliceKit_handleCaptionsSetWords(params);
    } else if ([method isEqualToString:@"captions.setXML"]) {
        result = SpliceKit_handleCaptionsSetXML(params);
    } else if ([method isEqualToString:@"captions.verify"]) {
        result = SpliceKit_handleCaptionsVerify(params);
    } else if ([method isEqualToString:@"captions.cleanup"]) {
        result = SpliceKit_handleCaptionsCleanup(params);
    }
    // native captions (FFAnchoredCaption objects in caption lane)
    else if ([method isEqualToString:@"nativeCaptions.generate"]) {
        result = SpliceKit_handleNativeCaptionsGenerate(params);
    } else if ([method isEqualToString:@"nativeCaptions.verify"]) {
        result = SpliceKit_handleNativeCaptionsVerify(params);
    }
    // scene detection
    else if ([method isEqualToString:@"scene.detect"]) {
        result = SpliceKit_handleDetectSceneChanges(params);
    }
    // effects browse/apply
    else if ([method isEqualToString:@"effects.listAvailable"]) {
        result = SpliceKit_handleEffectsListAvailable(params);
    } else if ([method isEqualToString:@"effects.apply"]) {
        result = SpliceKit_handleEffectsApply(params);
    } else if ([method isEqualToString:@"titles.insert"]) {
        result = SpliceKit_handleTitleInsert(params);
    } else if ([method isEqualToString:@"stabilize.subject"]) {
        result = SpliceKit_handleSubjectStabilize(params);
    }
    // transitions.* namespace
    else if ([method isEqualToString:@"transitions.list"]) {
        result = SpliceKit_handleTransitionsList(params);
    } else if ([method isEqualToString:@"transitions.apply"]) {
        result = SpliceKit_handleTransitionsApply(params);
    }
    // command.* namespace (command palette)
    else if ([method isEqualToString:@"command.show"]) {
        result = SpliceKit_handleCommandShow(params);
    } else if ([method isEqualToString:@"command.hide"]) {
        result = SpliceKit_handleCommandHide(params);
    } else if ([method isEqualToString:@"command.search"]) {
        result = SpliceKit_handleCommandSearch(params);
    } else if ([method isEqualToString:@"command.execute"]) {
        result = SpliceKit_handleCommandExecute(params);
    } else if ([method isEqualToString:@"command.ai"]) {
        result = SpliceKit_handleCommandAI(params);
    } else if ([method isEqualToString:@"command.aiGemma"]) {
        result = SpliceKit_handleCommandAIGemma(params);
    } else if ([method isEqualToString:@"command.aiAppleAgentic"]) {
        result = SpliceKit_handleCommandAIAppleAgentic(params);
    }
    // liveCam.* namespace
    else if ([method isEqualToString:@"liveCam.show"]) {
        result = SpliceKit_handleLiveCamShow(params);
    } else if ([method isEqualToString:@"liveCam.hide"]) {
        result = SpliceKit_handleLiveCamHide(params);
    } else if ([method isEqualToString:@"liveCam.status"]) {
        result = SpliceKit_handleLiveCamStatus(params);
    }
    // immersivePreview.* namespace
    else if ([method isEqualToString:@"immersivePreview.show"]) {
        result = SpliceKit_handleImmersivePreviewShow(params);
    } else if ([method isEqualToString:@"immersivePreview.hide"]) {
        result = SpliceKit_handleImmersivePreviewHide(params);
    } else if ([method isEqualToString:@"immersivePreview.status"]) {
        result = SpliceKit_handleImmersivePreviewStatus(params);
    } else if ([method isEqualToString:@"immersivePreview.resolveSelectedPath"]) {
        result = SpliceKit_handleImmersivePreviewResolveSelectedPath(params);
    } else if ([method isEqualToString:@"immersivePreview.loadSelected"]) {
        result = SpliceKit_handleImmersivePreviewLoadSelected(params);
    } else if ([method isEqualToString:@"immersivePreview.loadPath"]) {
        result = SpliceKit_handleImmersivePreviewLoadPath(params);
    } else if ([method isEqualToString:@"immersivePreview.setFrame"]) {
        result = SpliceKit_handleImmersivePreviewSetFrame(params);
    } else if ([method isEqualToString:@"immersivePreview.setEyeMode"]) {
        result = SpliceKit_handleImmersivePreviewSetEyeMode(params);
    } else if ([method isEqualToString:@"immersivePreview.setViewMode"]) {
        result = SpliceKit_handleImmersivePreviewSetViewMode(params);
    } else if ([method isEqualToString:@"immersivePreview.setViewport"]) {
        result = SpliceKit_handleImmersivePreviewSetViewport(params);
    } else if ([method isEqualToString:@"immersivePreview.refresh"]) {
        result = SpliceKit_handleImmersivePreviewRefresh(params);
    } else if ([method isEqualToString:@"immersivePreview.resetPerf"]) {
        result = SpliceKit_handleImmersivePreviewResetPerf(params);
    } else if ([method isEqualToString:@"immersivePreview.sendCurrentFrame"]) {
        result = SpliceKit_handleImmersivePreviewSendCurrentFrame(params);
    }
    // dualTimeline.* namespace
    else if ([method isEqualToString:@"dualTimeline.status"]) {
        result = SpliceKit_handleDualTimelineStatus(params);
    } else if ([method isEqualToString:@"dualTimeline.open"]) {
        result = SpliceKit_handleDualTimelineOpen(params);
    } else if ([method isEqualToString:@"dualTimeline.syncRoot"]) {
        result = SpliceKit_handleDualTimelineSyncRoot(params);
    } else if ([method isEqualToString:@"dualTimeline.openSelectedInSecondary"]) {
        result = SpliceKit_handleDualTimelineOpenSelectedInSecondary(params);
    } else if ([method isEqualToString:@"dualTimeline.focus"]) {
        result = SpliceKit_handleDualTimelineFocus(params);
    } else if ([method isEqualToString:@"dualTimeline.close"]) {
        result = SpliceKit_handleDualTimelineClose(params);
    } else if ([method isEqualToString:@"dualTimeline.togglePanel"]) {
        result = SpliceKit_handleDualTimelineTogglePanel(params);
    }
    // browser.* namespace
    else if ([method isEqualToString:@"browser.listClips"]) {
        result = SpliceKit_handleBrowserListClips(params);
    } else if ([method isEqualToString:@"browser.appendClip"]) {
        result = SpliceKit_handleBrowserAppendClip(params);
    } else if ([method isEqualToString:@"browser.insertClip"]) {
        result = SpliceKit_handleBrowserInsertClip(params);
    } else if ([method isEqualToString:@"browser.connectClip"]) {
        result = SpliceKit_handleBrowserConnectClip(params);
    } else if ([method isEqualToString:@"media.importFile"]) {
        result = SpliceKit_handleMediaImportFile(params);
    }
    // braw.* namespace
    else if ([method isEqualToString:@"braw.probe"]) {
        result = SpliceKit_handleBRAWProbe(params);
    } else if ([method isEqualToString:@"braw.providerProbe"]) {
        result = SpliceKit_handleBRAWProviderProbe(params);
    } else if ([method isEqualToString:@"braw.avProbe"]) {
        result = SpliceKit_handleBRAWAVProbe(params);
    } else if ([method isEqualToString:@"braw.describeImmersive"]) {
        result = SpliceKit_handleBRAWDescribeImmersive(params);
    } else if ([method isEqualToString:@"braw.readMotionSamples"]) {
        result = SpliceKit_handleBRAWReadMotionSamples(params);
    }
    // menu.* namespace
    else if ([method isEqualToString:@"menu.execute"]) {
        result = SpliceKit_handleMenuExecute(params);
    } else if ([method isEqualToString:@"menu.list"]) {
        result = SpliceKit_handleMenuList(params);
    }
    // inspector.* namespace
    else if ([method isEqualToString:@"inspector.get"]) {
        result = SpliceKit_handleInspectorGet(params);
    } else if ([method isEqualToString:@"inspector.set"]) {
        result = SpliceKit_handleInspectorSet(params);
    } else if ([method isEqualToString:@"inspector.getTitle"]) {
        result = SpliceKit_handleInspectorGetTitle(params);
    }
    // view.* namespace
    else if ([method isEqualToString:@"view.toggle"]) {
        result = SpliceKit_handleViewToggle(params);
    } else if ([method isEqualToString:@"view.workspace"]) {
        result = SpliceKit_handleWorkspace(params);
    }
    // roles.* namespace
    else if ([method isEqualToString:@"roles.assign"]) {
        result = SpliceKit_handleRolesAssign(params);
    }
    // mixer.* namespace
    else if ([method isEqualToString:@"mixer.getState"]) {
        result = SpliceKit_handleMixerGetState(params);
    } else if ([method isEqualToString:@"mixer.setVolume"]) {
        result = SpliceKit_handleMixerSetVolume(params);
    } else if ([method isEqualToString:@"mixer.setSolo"]) {
        result = SpliceKit_handleMixerSetSolo(params);
    } else if ([method isEqualToString:@"mixer.setMute"]) {
        result = SpliceKit_handleMixerSetMute(params);
    } else if ([method isEqualToString:@"mixer.applyBusEffect"]) {
        result = SpliceKit_handleMixerApplyBusEffect(params);
    } else if ([method isEqualToString:@"mixer.openBusEffect"]) {
        result = SpliceKit_handleMixerOpenBusEffect(params);
    } else if ([method isEqualToString:@"mixer.setBusEffectEnabled"]) {
        result = SpliceKit_handleMixerSetBusEffectEnabled(params);
    } else if ([method isEqualToString:@"mixer.removeBusEffect"]) {
        result = SpliceKit_handleMixerRemoveBusEffect(params);
    } else if ([method isEqualToString:@"mixer.setMasterVolume"]) {
        result = SpliceKit_handleMixerSetMasterVolume(params);
    } else if ([method isEqualToString:@"mixer.volumeBegin"]) {
        result = SpliceKit_handleMixerVolumeBegin(params);
    } else if ([method isEqualToString:@"mixer.volumeEnd"]) {
        result = SpliceKit_handleMixerVolumeEnd(params);
    } else if ([method isEqualToString:@"mixer.setAllVolumes"]) {
        result = SpliceKit_handleMixerSetAllVolumes(params);
    } else if ([method isEqualToString:@"mixer.open"]) {
        SpliceKit_executeOnMainThread(^{
            Class cls = objc_getClass("SpliceKitMixerPanel");
            if (cls) ((void (*)(id, SEL))objc_msgSend)(
                ((id (*)(id, SEL))objc_msgSend)((id)cls, @selector(sharedPanel)), @selector(showPanel));
        });
        result = @{@"status": @"ok", @"message": @"Mixer panel opened"};
    } else if ([method isEqualToString:@"mixer.close"]) {
        SpliceKit_executeOnMainThread(^{
            Class cls = objc_getClass("SpliceKitMixerPanel");
            if (cls) ((void (*)(id, SEL))objc_msgSend)(
                ((id (*)(id, SEL))objc_msgSend)((id)cls, @selector(sharedPanel)), @selector(hidePanel));
        });
        result = @{@"status": @"ok", @"message": @"Mixer panel closed"};
    } else if ([method isEqualToString:@"mixer.debug"]) {
        __block NSDictionary *debugResult = nil;
        SpliceKit_executeOnMainThread(^{
            Class cls = objc_getClass("SpliceKitMixerPanel");
            if (cls) {
                id panel = ((id (*)(id, SEL))objc_msgSend)((id)cls, @selector(sharedPanel));
                debugResult = ((NSDictionary * (*)(id, SEL))objc_msgSend)(panel, NSSelectorFromString(@"debugState"));
            }
        });
        result = debugResult ?: @{@"error": @"Panel not found"};
    }
    // audioBusDiagnostics.* namespace
    else if ([method hasPrefix:@"audioBusDiagnostics."]) {
        result = SpliceKit_handleAudioBusDiagnostics(method, params);
    }
    // share.* namespace
    else if ([method isEqualToString:@"share.export"]) {
        result = SpliceKit_handleShareExport(params);
    }
    // project.* namespace
    else if ([method isEqualToString:@"project.create"]) {
        result = SpliceKit_handleProjectCreate(params);
    } else if ([method isEqualToString:@"project.createEvent"]) {
        result = SpliceKit_handleEventCreate(params);
    } else if ([method isEqualToString:@"project.createLibrary"]) {
        result = SpliceKit_handleLibraryCreate(params);
    } else if ([method isEqualToString:@"project.open"]) {
        result = SpliceKit_handleProjectOpen(params);
    }
    // urlImport.* namespace
    else if ([method isEqualToString:@"urlImport.start"]) {
        result = SpliceKitURLImport_start(params);
    } else if ([method isEqualToString:@"urlImport.import"]) {
        result = SpliceKitURLImport_importSync(params);
    } else if ([method isEqualToString:@"urlImport.status"]) {
        result = SpliceKitURLImport_status(params);
    } else if ([method isEqualToString:@"urlImport.cancel"]) {
        result = SpliceKitURLImport_cancel(params);
    }
    // timeline lane selection
    else if ([method isEqualToString:@"timeline.selectClipInLane"]) {
        result = SpliceKit_handleSelectClipAtPlayheadLane(params);
    }
    // viewer capture
    else if ([method isEqualToString:@"viewer.capture"]) {
        result = SpliceKit_handleCaptureViewer(params);
    }
    // timeline capture
    else if ([method isEqualToString:@"timeline.capture"]) {
        result = SpliceKit_handleCaptureTimeline(params);
    }
    // inspector capture
    else if ([method isEqualToString:@"inspector.capture"]) {
        result = SpliceKit_handleCaptureInspector(params);
    }
    // fcpxml export (programmatic, no dialog)
    else if ([method isEqualToString:@"fcpxml.export"]) {
        result = SpliceKit_handleFCPXMLExport(params);
    }
    // tool.* namespace
    else if ([method isEqualToString:@"tool.select"]) {
        result = SpliceKit_handleToolSelect(params);
    }
    // dialog.* namespace
    else if ([method isEqualToString:@"dialog.detect"]) {
        result = SpliceKit_handleDialogDetect(params);
    } else if ([method isEqualToString:@"dialog.click"]) {
        result = SpliceKit_handleDialogClick(params);
    } else if ([method isEqualToString:@"dialog.fill"]) {
        result = SpliceKit_handleDialogFill(params);
    } else if ([method isEqualToString:@"dialog.checkbox"]) {
        result = SpliceKit_handleDialogCheckbox(params);
    } else if ([method isEqualToString:@"dialog.popup"]) {
        result = SpliceKit_handleDialogPopup(params);
    } else if ([method isEqualToString:@"dialog.dismiss"]) {
        result = SpliceKit_handleDialogDismiss(params);
    }
    // viewer.* namespace
    else if ([method isEqualToString:@"viewer.getZoom"]) {
        result = SpliceKit_handleViewerGetZoom(params);
    } else if ([method isEqualToString:@"viewer.setZoom"]) {
        result = SpliceKit_handleViewerSetZoom(params);
    }
    // backgroundRender.* namespace
    else if ([method isEqualToString:@"backgroundRender.status"]) {
        result = SpliceKit_handleBackgroundRenderStatus(params);
    } else if ([method isEqualToString:@"backgroundRender.control"]) {
        result = SpliceKit_handleBackgroundRenderControl(params);
    }
    // options.* namespace
    else if ([method isEqualToString:@"options.get"]) {
        result = SpliceKit_handleOptionsGet(params);
    } else if ([method isEqualToString:@"options.set"]) {
        result = SpliceKit_handleOptionsSet(params);
    }
    // beats.* namespace
    else if ([method isEqualToString:@"beats.detect"]) {
        result = SpliceKit_handleBeatsDetect(params);
    }
    // flexmusic.* namespace
    else if ([method isEqualToString:@"flexmusic.listSongs"]) {
        result = SpliceKit_handleFlexMusicListSongs(params);
    } else if ([method isEqualToString:@"flexmusic.getSong"]) {
        result = SpliceKit_handleFlexMusicGetSong(params);
    } else if ([method isEqualToString:@"flexmusic.getTiming"]) {
        result = SpliceKit_handleFlexMusicGetTiming(params);
    } else if ([method isEqualToString:@"flexmusic.renderToFile"]) {
        result = SpliceKit_handleFlexMusicRender(params);
    } else if ([method isEqualToString:@"flexmusic.addToTimeline"]) {
        result = SpliceKit_handleFlexMusicAddToTimeline(params);
    }
    // montage.* namespace
    else if ([method isEqualToString:@"montage.analyzeClips"]) {
        result = SpliceKit_handleMontageAnalyze(params);
    } else if ([method isEqualToString:@"montage.planEdit"]) {
        result = SpliceKit_handleMontagePlan(params);
    } else if ([method isEqualToString:@"montage.assemble"]) {
        result = SpliceKit_handleMontageAssemble(params);
    } else if ([method isEqualToString:@"montage.auto"]) {
        result = SpliceKit_handleMontageAuto(params);
    }
    // sections.* namespace (custom timeline bar)
    else if ([method isEqualToString:@"sections.show"]) {
        result = SpliceKit_handleSectionsShow(params);
    } else if ([method isEqualToString:@"sections.hide"]) {
        result = SpliceKit_handleSectionsHide(params);
    } else if ([method isEqualToString:@"sections.add"]) {
        result = SpliceKit_handleSectionsAdd(params);
    } else if ([method isEqualToString:@"sections.remove"]) {
        result = SpliceKit_handleSectionsRemove(params);
    } else if ([method isEqualToString:@"sections.setColor"]) {
        result = SpliceKit_handleSectionsSetColor(params);
    } else if ([method isEqualToString:@"sections.get"]) {
        result = SpliceKit_handleSectionsGet(params);
    }
    // structure.* namespace
    else if ([method isEqualToString:@"structure.generateBlocks"]) {
        result = SpliceKit_handleStructureGenerateBlocks(params);
    } else if ([method isEqualToString:@"structure.generateCaptions"]) {
        result = SpliceKit_handleStructureGenerateCaptions(params);
    } else if ([method isEqualToString:@"structure.remove"]) {
        result = SpliceKit_handleStructureRemove(params);
    } else if ([method isEqualToString:@"structure.toggle"]) {
        result = SpliceKit_handleStructureToggle(params);
    }
    // debug.* namespace
    else if ([method isEqualToString:@"debug.getConfig"]) {
        result = SpliceKit_handleDebugGetConfig(params);
    } else if ([method isEqualToString:@"debug.setConfig"]) {
        result = SpliceKit_changeDebugDefaults(SpliceKit_handleDebugSetConfig, params);
    } else if ([method isEqualToString:@"debug.resetConfig"]) {
        result = SpliceKit_changeDebugDefaults(SpliceKit_handleDebugResetConfig, params);
    } else if ([method isEqualToString:@"debug.enablePreset"]) {
        result = SpliceKit_changeDebugDefaults(SpliceKit_handleDebugEnablePreset, params);
    } else if ([method isEqualToString:@"debug.startFramerateMonitor"]) {
        result = SpliceKit_handleDebugStartFramerateMonitor(params);
    } else if ([method isEqualToString:@"debug.stopFramerateMonitor"]) {
        result = SpliceKit_handleDebugStopFramerateMonitor(params);
    } else if ([method isEqualToString:@"debug.dumpRuntimeMetadata"]) {
        result = SpliceKit_handleDumpRuntimeMetadata(params);
    } else if ([method isEqualToString:@"debug.listLoadedImages"]) {
        result = SpliceKit_handleListLoadedImages(params);
    } else if ([method isEqualToString:@"debug.getImageSections"]) {
        result = SpliceKit_handleGetImageSections(params);
    } else if ([method isEqualToString:@"debug.getImageSymbols"]) {
        result = SpliceKit_handleGetImageSymbols(params);
    } else if ([method isEqualToString:@"debug.getNotificationNames"]) {
        result = SpliceKit_handleGetNotificationNames(params);
    }
    // debug tools: tracing, watching, crash handling, threads, eval, plugins, notifications
    else if ([method isEqualToString:@"debug.traceMethod"]) {
        result = SpliceKit_handleDebugTraceMethod(params);
    } else if ([method isEqualToString:@"debug.watch"]) {
        result = SpliceKit_handleDebugWatch(params);
    } else if ([method isEqualToString:@"debug.crashHandler"]) {
        result = SpliceKit_handleDebugCrashHandler(params);
    } else if ([method isEqualToString:@"debug.threads"]) {
        result = SpliceKit_handleDebugThreads(params);
    } else if ([method isEqualToString:@"debug.eval"]) {
        result = SpliceKit_handleDebugEval(params);
    } else if ([method isEqualToString:@"debug.loadPlugin"]) {
        result = SpliceKit_handleDebugLoadPlugin(params);
    } else if ([method isEqualToString:@"debug.observeNotification"]) {
        result = SpliceKit_handleDebugObserveNotification(params);
    } else if ([method isEqualToString:@"debug.showSettingsPanel"]) {
        result = SpliceKit_handleDebugShowSettingsPanel(params);
    } else if ([method isEqualToString:@"debug.installMenuBar"]) {
        result = SpliceKit_handleDebugInstallMenuBar(params);
    } else if ([method isEqualToString:@"debug.breakpoint"]) {
        result = SpliceKit_handleDebugBreakpoint(params);
    }
    // lua.* namespace — embedded Lua scripting engine
    else if ([method isEqualToString:@"lua.execute"]) {
        result = SpliceKit_handleLuaExecute(params);
    } else if ([method isEqualToString:@"lua.executeFile"]) {
        result = SpliceKit_handleLuaExecuteFile(params);
    } else if ([method isEqualToString:@"lua.reset"]) {
        result = SpliceKit_handleLuaReset(params);
    } else if ([method isEqualToString:@"lua.getState"]) {
        result = SpliceKit_handleLuaGetState(params);
    } else if ([method isEqualToString:@"lua.watch"]) {
        result = SpliceKit_handleLuaWatch(params);
    }
    else {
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

#pragma mark - Client Handler
//
// Each client gets its own thread (via GCD). The protocol is dead simple:
// one JSON-RPC request per line, one JSON response per line. No framing,
// no content-length headers — just newline-delimited JSON over TCP.
//
// Framing, replies and events belong to the transport in SpliceKitPluginV2.m.
static void SpliceKit_handleClient(int clientFd) {
    SpliceKitV2ServeClientFd(clientFd, ^NSDictionary *(NSDictionary *request) {
        return SpliceKit_handleRequest(request);
    });
}

#pragma mark - Server
//
// Sets up the TCP listener on 127.0.0.1:9876. We use TCP instead of a Unix
// domain socket because FCP's sandbox is more permissive with network.server
// than with filesystem access. Localhost-only, so nothing's exposed to the network.
//
// We use a GCD dispatch source for accept() instead of a blocking loop.
// This means we don't hold a thread hostage just to wait for connections,
// and the server shuts down cleanly when FCP quits.
//
void SpliceKit_startControlServer(void) {
    int serverFd = socket(AF_INET, SOCK_STREAM, 0);
    if (serverFd < 0) {
        SpliceKit_log(@"ERROR: Failed to create TCP socket: %s", strerror(errno));
        return;
    }

    // SO_REUSEADDR lets us rebind immediately after FCP restarts,
    // instead of waiting for the kernel's TIME_WAIT to expire
    int optval = 1;
    setsockopt(serverFd, SOL_SOCKET, SO_REUSEADDR, &optval, sizeof(optval));

    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);  // localhost only — never exposed to the network
    addr.sin_port = htons(SPLICEKIT_TCP_PORT);

    if (bind(serverFd, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
        SpliceKit_log(@"ERROR: Failed to bind TCP port %d: %s", SPLICEKIT_TCP_PORT, strerror(errno));
        close(serverFd);
        return;
    }

    if (listen(serverFd, 5) < 0) {
        SpliceKit_log(@"ERROR: Failed to listen: %s", strerror(errno));
        close(serverFd);
        return;
    }

    sServerFd = serverFd;

    SpliceKit_log(@"================================================");
    SpliceKit_log(@"Control server listening on 127.0.0.1:%d", SPLICEKIT_TCP_PORT);
    SpliceKit_log(@"================================================");
    SpliceKit_markServerReady();

    // dispatch_source fires our handler whenever there's a pending connection
    // to accept. Much cleaner than a while(true) accept() loop.
    dispatch_source_t acceptSource = dispatch_source_create(
        DISPATCH_SOURCE_TYPE_READ, serverFd, 0,
        dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0));

    dispatch_source_set_event_handler(acceptSource, ^{
        int clientFd = accept(serverFd, NULL, NULL);
        if (clientFd < 0) return;
        int enabled = 1;
        setsockopt(clientFd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, sizeof(enabled));
        setsockopt(clientFd, IPPROTO_TCP, TCP_NODELAY, &enabled, sizeof(enabled));
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            SpliceKit_handleClient(clientFd);
        });
    });

    dispatch_source_set_cancel_handler(acceptSource, ^{
        close(serverFd);
        sServerFd = -1;
        SpliceKit_log(@"Server socket closed");
    });

    dispatch_resume(acceptSource);

    // Cancel the source on app termination
    [[NSNotificationCenter defaultCenter]
        addObserverForName:NSApplicationWillTerminateNotification
        object:nil queue:nil usingBlock:^(NSNotification *note) {
            SpliceKitV2CloseAllConnections();
            SpliceKit_log(@"App terminating — cancelling server");
            dispatch_source_cancel(acceptSource);
        }];
}
