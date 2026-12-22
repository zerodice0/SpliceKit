//
//  SpliceKitSentry.m
//  Crash and error reporting for the injected runtime.
//

#import "SpliceKitSentry.h"
#import "SpliceKit.h"
#import <Sentry/Sentry.h>
#import <dlfcn.h>
#import <os/lock.h>

static BOOL sRuntimeStarted = NO;
static BOOL sRuntimeEnabled = NO;
static BOOL sRuntimeLogsEnabled = NO;
static NSString *sRuntimeLaunchPhase = @"constructor";
static NSString *sRuntimeLastRPCMethod = nil;
static os_unfair_lock sRuntimeLastRPCMethodLock = OS_UNFAIR_LOCK_INIT;

static NSString *SpliceKit_sentryLastRPCMethod(void) {
    os_unfair_lock_lock(&sRuntimeLastRPCMethodLock);
    NSString *method = sRuntimeLastRPCMethod;
    os_unfair_lock_unlock(&sRuntimeLastRPCMethodLock);
    return method;
}
static NSDictionary *sRuntimeConfig = nil;
static NSString *sRuntimeConfigSource = nil;
static NSString * const kSpliceKitSentryDSN =
    @"https://56fa8ecde3c66d354606805ac2064c54@o4511243520966656.ingest.us.sentry.io/4511243525423104";

static BOOL SpliceKit_sentryParseBool(id value, BOOL defaultValue) {
    if ([value isKindOfClass:[NSNumber class]]) {
        return [value boolValue];
    }
    if ([value isKindOfClass:[NSString class]]) {
        NSString *normalized = [[(NSString *)value stringByTrimmingCharactersInSet:
                                 [NSCharacterSet whitespaceAndNewlineCharacterSet]] lowercaseString];
        if ([normalized isEqualToString:@"1"] ||
            [normalized isEqualToString:@"true"] ||
            [normalized isEqualToString:@"yes"] ||
            [normalized isEqualToString:@"on"]) {
            return YES;
        }
        if ([normalized isEqualToString:@"0"] ||
            [normalized isEqualToString:@"false"] ||
            [normalized isEqualToString:@"no"] ||
            [normalized isEqualToString:@"off"]) {
            return NO;
        }
    }
    return defaultValue;
}

static NSString *SpliceKit_sentryScrubString(NSString *value) {
    if (![value isKindOfClass:[NSString class]]) {
        return value;
    }
    NSString *result = [value copy];
    NSString *home = NSHomeDirectory();
    if (home.length > 0) {
        result = [result stringByReplacingOccurrencesOfString:home withString:@"~"];
    }
    return result;
}

static id SpliceKit_sentryScrubObject(id value) {
    if ([value isKindOfClass:[NSString class]]) {
        return SpliceKit_sentryScrubString(value);
    }
    if ([value isKindOfClass:[NSArray class]]) {
        NSMutableArray *items = [NSMutableArray array];
        for (id item in (NSArray *)value) {
            [items addObject:SpliceKit_sentryScrubObject(item) ?: [NSNull null]];
        }
        return items;
    }
    if ([value isKindOfClass:[NSDictionary class]]) {
        NSMutableDictionary *dict = [NSMutableDictionary dictionary];
        for (id key in (NSDictionary *)value) {
            NSString *stringKey = [key isKindOfClass:[NSString class]] ? key : [key description];
            id scrubbed = SpliceKit_sentryScrubObject(((NSDictionary *)value)[key]);
            if (scrubbed) {
                dict[stringKey] = scrubbed;
            }
        }
        return dict;
    }
    return value;
}

static NSString *SpliceKit_sentryFrameworkResourcePath(void) {
    Dl_info info;
    if (dladdr((const void *)&SpliceKit_sentryStartRuntime, &info) == 0 || info.dli_fname == NULL) {
        return nil;
    }

    NSString *binaryPath = [NSString stringWithUTF8String:info.dli_fname];
    if (binaryPath.length == 0) {
        return nil;
    }

    return [[[binaryPath stringByDeletingLastPathComponent] stringByAppendingPathComponent:@"Resources"]
        stringByAppendingPathComponent:@"SpliceKitSentryConfig.plist"];
}

static NSDictionary *SpliceKit_loadRuntimeConfig(void) {
    if (sRuntimeConfig) {
        return sRuntimeConfig;
    }

    NSMutableDictionary *config = [NSMutableDictionary dictionary];

    NSArray<NSString *> *candidates = @[
        NSProcessInfo.processInfo.environment[@"SPLICEKIT_SENTRY_CONFIG"] ?: @"",
        [[NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/SpliceKit"]
            stringByAppendingPathComponent:@"SpliceKitSentryConfig.plist"],
        SpliceKit_sentryFrameworkResourcePath() ?: @"",
        [[[NSBundle mainBundle] resourcePath] stringByAppendingPathComponent:@"SpliceKitSentryConfig.plist"] ?: @""
    ];

    for (NSString *candidate in candidates) {
        if (candidate.length == 0) continue;
        NSDictionary *loaded = [NSDictionary dictionaryWithContentsOfFile:candidate];
        if (loaded.count > 0) {
            [config addEntriesFromDictionary:loaded];
            sRuntimeConfigSource = [candidate copy];
            break;
        }
    }

    NSString *environment = NSProcessInfo.processInfo.environment[@"SPLICEKIT_SENTRY_ENVIRONMENT"];
    if (environment.length > 0) config[@"Environment"] = environment;
    NSString *disabled = NSProcessInfo.processInfo.environment[@"SPLICEKIT_SENTRY_DISABLED"];
    if (disabled.length > 0) config[@"Enabled"] = @(!SpliceKit_sentryParseBool(disabled, NO));
    NSString *enabled = NSProcessInfo.processInfo.environment[@"SPLICEKIT_SENTRY_ENABLED"];
    if (enabled.length > 0) config[@"Enabled"] = @(SpliceKit_sentryParseBool(enabled, YES));
    NSString *enableLogs = NSProcessInfo.processInfo.environment[@"SPLICEKIT_SENTRY_ENABLE_LOGS"];
    if (enableLogs.length == 0) {
        enableLogs = NSProcessInfo.processInfo.environment[@"SPLICEKIT_SENTRY_LOGS_ENABLED"];
    }
    if (enableLogs.length > 0) config[@"EnableLogs"] = @(SpliceKit_sentryParseBool(enableLogs, YES));

    if (![config[@"ReleaseName"] isKindOfClass:[NSString class]] || [config[@"ReleaseName"] length] == 0) {
        config[@"ReleaseName"] = [NSString stringWithFormat:@"splicekit@%s", SPLICEKIT_VERSION];
    }
    if (![config[@"Environment"] isKindOfClass:[NSString class]] || [config[@"Environment"] length] == 0) {
        config[@"Environment"] = @"production";
    }
    if (config[@"Enabled"] == nil) {
        config[@"Enabled"] = @YES;
    }
    if (config[@"EnableLogs"] == nil) {
        config[@"EnableLogs"] = @YES;
    }

    sRuntimeConfig = [config copy];
    if (sRuntimeConfigSource.length == 0) {
        sRuntimeConfigSource = @"defaults";
    }
    return sRuntimeConfig;
}

static NSString *SpliceKit_runtimeLogTail(NSString *name, NSUInteger maxCharacters) {
    NSString *path = [[NSHomeDirectory() stringByAppendingPathComponent:@"Library/Logs/SpliceKit"]
        stringByAppendingPathComponent:name];
    NSString *text = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
    if (text.length == 0) {
        return nil;
    }
    NSString *trimmed = [text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (trimmed.length <= maxCharacters) {
        return SpliceKit_sentryScrubString(trimmed);
    }
    return SpliceKit_sentryScrubString([trimmed substringFromIndex:trimmed.length - maxCharacters]);
}

static NSString *SpliceKit_runtimeCacheDirectory(void) {
    NSString *cacheDir = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/SpliceKit/Sentry/runtime"];
    [[NSFileManager defaultManager] createDirectoryAtPath:cacheDir
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:nil];
    return cacheDir;
}

static BOOL SpliceKit_eventTouchesSpliceKit(SentryEvent *event) {
    BOOL (^frameMatches)(SentryFrame *) = ^BOOL(SentryFrame *frame) {
        NSArray<NSString *> *parts = @[
            frame.package ?: @"",
            frame.module ?: @"",
            frame.function ?: @"",
            frame.fileName ?: @""
        ];
        for (NSString *part in parts) {
            if ([part rangeOfString:@"SpliceKit" options:NSCaseInsensitiveSearch].location != NSNotFound) {
                return YES;
            }
        }
        return NO;
    };

    for (SentryThread *thread in event.threads ?: @[]) {
        for (SentryFrame *frame in thread.stacktrace.frames ?: @[]) {
            if (frameMatches(frame)) {
                return YES;
            }
        }
    }
    for (SentryException *exception in event.exceptions ?: @[]) {
        for (SentryFrame *frame in exception.stacktrace.frames ?: @[]) {
            if (frameMatches(frame)) {
                return YES;
            }
        }
    }
    return NO;
}

static SentryEvent *SpliceKit_runtimeBeforeSend(SentryEvent *event) {
    event.user = nil;

    NSMutableDictionary<NSString *, NSString *> *tags = [event.tags mutableCopy] ?: [NSMutableDictionary dictionary];
    tags[@"component"] = @"runtime";
    tags[@"splicekit_loaded"] = @"true";
    tags[@"startup_phase"] = sRuntimeLaunchPhase ?: @"unknown";
    tags[@"splicekit_in_stack"] = SpliceKit_eventTouchesSpliceKit(event) ? @"true" : @"false";
    NSString *lastMethod = SpliceKit_sentryLastRPCMethod();
    if (lastMethod.length > 0) {
        tags[@"last_rpc_method"] = SpliceKit_sentryScrubString(lastMethod);
    }
    event.tags = tags;

    NSMutableDictionary *extra = [event.extra mutableCopy] ?: [NSMutableDictionary dictionary];
    extra[@"splicekit_launch_phase"] = sRuntimeLaunchPhase ?: @"unknown";
    if (lastMethod.length > 0) {
        extra[@"splicekit_last_rpc_method"] = SpliceKit_sentryScrubString(lastMethod);
    }
    event.extra = SpliceKit_sentryScrubObject(extra);

    if (event.message.message.length > 0) {
        event.message.message = SpliceKit_sentryScrubString(event.message.message);
    }
    if (event.logger.length > 0) {
        event.logger = SpliceKit_sentryScrubString(event.logger);
    }
    if (event.extra) {
        event.extra = SpliceKit_sentryScrubObject(event.extra);
    }

    return event;
}

static SentryLog *SpliceKit_runtimeBeforeSendLog(SentryLog *log) {
    if (log.body.length > 0) {
        log.body = SpliceKit_sentryScrubString(log.body);
    }
    return log;
}

static void SpliceKit_configureRuntimeScope(SentryScope *scope, NSString *context, NSDictionary *data) {
    [scope setTagValue:@"runtime" forKey:@"component"];
    [scope setTagValue:@"true" forKey:@"splicekit_loaded"];
    [scope setTagValue:sRuntimeLaunchPhase ?: @"unknown" forKey:@"startup_phase"];
    if (context.length > 0) {
        [scope setTagValue:SpliceKit_sentryScrubString(context) forKey:@"splicekit_context"];
    }
    NSString *lastMethod = SpliceKit_sentryLastRPCMethod();
    if (lastMethod.length > 0) {
        [scope setTagValue:SpliceKit_sentryScrubString(lastMethod) forKey:@"last_rpc_method"];
    }
    if (data.count > 0) {
        [scope setContextValue:SpliceKit_sentryScrubObject(data) forKey:@"splicekit"];
    }
}

BOOL SpliceKit_sentryRuntimeEnabled(void) {
    return sRuntimeEnabled;
}

NSDictionary *SpliceKit_sentryRuntimeStatus(void) {
    NSDictionary *config = SpliceKit_loadRuntimeConfig();
    return @{
        @"started": @(sRuntimeStarted),
        @"enabled": @(sRuntimeEnabled),
        @"logsEnabled": @(sRuntimeLogsEnabled),
        @"sdkEnabled": @([SentrySDK isEnabled]),
        @"launchPhase": sRuntimeLaunchPhase ?: @"unknown",
        @"lastRPCMethod": SpliceKit_sentryLastRPCMethod() ?: @"",
        @"configSource": sRuntimeConfigSource ?: @"",
        @"config": config ?: @{},
    };
}

void SpliceKit_sentrySetLaunchPhase(NSString *phase) {
    sRuntimeLaunchPhase = phase.length > 0 ? [phase copy] : @"unknown";
    if (!sRuntimeEnabled) return;
    [SentrySDK configureScope:^(SentryScope *scope) {
        [scope setTagValue:sRuntimeLaunchPhase forKey:@"startup_phase"];
    }];
}

void SpliceKit_sentrySetLastRPCMethod(NSString *method) {
    NSString *snapshot = method.length > 0 ? [method copy] : nil;
    os_unfair_lock_lock(&sRuntimeLastRPCMethodLock);
    sRuntimeLastRPCMethod = snapshot;
    os_unfair_lock_unlock(&sRuntimeLastRPCMethodLock);
    if (!sRuntimeEnabled || !snapshot) return;
    [SentrySDK configureScope:^(SentryScope *scope) {
        NSString *lastMethod = SpliceKit_sentryLastRPCMethod();
        if (lastMethod) {
            [scope setTagValue:SpliceKit_sentryScrubString(lastMethod) forKey:@"last_rpc_method"];
        }
    }];
}

void SpliceKit_sentryAddBreadcrumb(NSString *category, NSString *message, NSDictionary *data) {
    if (!sRuntimeEnabled || message.length == 0) return;

    SentryBreadcrumb *crumb = [[SentryBreadcrumb alloc] initWithLevel:kSentryLevelInfo
                                                             category:category.length > 0 ? category : @"splicekit"];
    crumb.type = @"default";
    crumb.origin = @"splicekit.runtime";
    crumb.message = SpliceKit_sentryScrubString(message);
    if (data.count > 0) {
        crumb.data = SpliceKit_sentryScrubObject(data);
    }
    [SentrySDK addBreadcrumb:crumb];
}

static NSDictionary<NSString *, id> *SpliceKit_sentryBuildLogAttributes(NSString *category, NSDictionary *attributes) {
    NSMutableDictionary<NSString *, id> *result = [NSMutableDictionary dictionary];
    result[@"component"] = @"runtime";
    result[@"category"] = category.length > 0 ? SpliceKit_sentryScrubString(category) : @"splicekit.log";
    result[@"startup_phase"] = sRuntimeLaunchPhase ?: @"unknown";
    result[@"splicekit_version"] = [NSString stringWithUTF8String:SPLICEKIT_VERSION];
    NSString *lastMethod = SpliceKit_sentryLastRPCMethod();
    if (lastMethod.length > 0) {
        result[@"last_rpc_method"] = SpliceKit_sentryScrubString(lastMethod);
    }

    NSDictionary *scrubbedAttributes = SpliceKit_sentryScrubObject(attributes);
    for (id key in scrubbedAttributes) {
        NSString *stringKey = [key isKindOfClass:[NSString class]] ? key : [key description];
        id value = scrubbedAttributes[key];
        if (!stringKey.length || !value || value == [NSNull null]) {
            continue;
        }
        if ([value isKindOfClass:[NSString class]] || [value isKindOfClass:[NSNumber class]]) {
            result[stringKey] = value;
        } else {
            result[stringKey] = SpliceKit_sentryScrubString([value description]);
        }
    }
    return result;
}

static SentryLevel SpliceKit_sentryLogLevelForMessage(NSString *message) {
    NSString *lower = [message lowercaseString];
    if ([lower rangeOfString:@"fatal"].location != NSNotFound ||
        [lower rangeOfString:@"crash"].location != NSNotFound) {
        return kSentryLevelFatal;
    }
    if ([lower rangeOfString:@"error"].location != NSNotFound ||
        [lower rangeOfString:@"exception"].location != NSNotFound ||
        [lower rangeOfString:@"failed"].location != NSNotFound ||
        [lower rangeOfString:@"failure"].location != NSNotFound) {
        return kSentryLevelError;
    }
    if ([lower rangeOfString:@"warn"].location != NSNotFound) {
        return kSentryLevelWarning;
    }
    if ([lower rangeOfString:@"debug"].location != NSNotFound) {
        return kSentryLevelDebug;
    }
    return kSentryLevelInfo;
}

void SpliceKit_sentryLog(NSString *message, NSString *category, NSDictionary *attributes) {
    if (!sRuntimeEnabled || !sRuntimeLogsEnabled || message.length == 0) return;

    @try {
        NSString *body = SpliceKit_sentryScrubString(message);
        NSDictionary *logAttributes = SpliceKit_sentryBuildLogAttributes(category, attributes);
        SentryLogger *logger = [SentrySDK logger];
        switch (SpliceKit_sentryLogLevelForMessage(body)) {
            case kSentryLevelFatal:
                [logger fatal:body attributes:logAttributes];
                break;
            case kSentryLevelError:
                [logger error:body attributes:logAttributes];
                break;
            case kSentryLevelWarning:
                [logger warn:body attributes:logAttributes];
                break;
            case kSentryLevelDebug:
                [logger debug:body attributes:logAttributes];
                break;
            case kSentryLevelNone:
            case kSentryLevelInfo:
            default:
                [logger info:body attributes:logAttributes];
                break;
        }
    } @catch (__unused NSException *exception) {
    }
}

void SpliceKit_sentryCaptureMessage(NSString *message, NSString *context, NSDictionary *data) {
    if (!sRuntimeEnabled || message.length == 0) return;
    [SentrySDK captureMessage:SpliceKit_sentryScrubString(message) withScopeBlock:^(SentryScope *scope) {
        SpliceKit_configureRuntimeScope(scope, context, data);
        [scope setLevel:kSentryLevelError];
    }];
}

void SpliceKit_sentryCaptureException(NSException *exception, NSString *context, NSDictionary *data) {
    if (!sRuntimeEnabled || exception == nil) return;
    [SentrySDK captureException:exception withScopeBlock:^(SentryScope *scope) {
        SpliceKit_configureRuntimeScope(scope, context, data);
        [scope setLevel:kSentryLevelError];
    }];
}

void SpliceKit_sentryCaptureNSError(NSError *error, NSString *context, NSDictionary *data) {
    if (!sRuntimeEnabled || error == nil) return;
    [SentrySDK captureError:error withScopeBlock:^(SentryScope *scope) {
        SpliceKit_configureRuntimeScope(scope, context, data);
        [scope setLevel:kSentryLevelError];
    }];
}

void SpliceKit_sentryStartRuntime(void) {
    if (sRuntimeStarted) {
        return;
    }
    sRuntimeStarted = YES;

    NSDictionary *config = SpliceKit_loadRuntimeConfig();
    NSString *releaseName = config[@"ReleaseName"];
    NSString *environment = config[@"Environment"];
    BOOL sentryEnabled = SpliceKit_sentryParseBool(config[@"Enabled"], YES);
    BOOL logsEnabled = SpliceKit_sentryParseBool(config[@"EnableLogs"], YES);
    NSString *cacheDirectoryPath = SpliceKit_runtimeCacheDirectory();
    __block BOOL crashedLastRun = NO;
    __block NSDictionary *crashSummary = nil;

    if (!sentryEnabled) {
        sRuntimeEnabled = NO;
        sRuntimeLogsEnabled = NO;
        if ([SentrySDK respondsToSelector:@selector(close)]) {
            [SentrySDK close];
        }
        SpliceKit_log(@"Sentry runtime disabled by config (%@)", sRuntimeConfigSource ?: @"unknown");
        return;
    }

    [SentrySDK startWithConfigureOptions:^(SentryOptions *options) {
        options.dsn = kSpliceKitSentryDSN;
        options.debug = YES;
        options.releaseName = releaseName;
        options.environment = environment;
        options.dist = [NSString stringWithUTF8String:SPLICEKIT_VERSION];
        options.cacheDirectoryPath = cacheDirectoryPath;
        options.sendDefaultPii = YES;
        options.sampleRate = @1.0;
        options.enableCrashHandler = YES;
        options.enableUncaughtNSExceptionReporting = YES;
        options.enableSwizzling = YES;
        options.enableAutoSessionTracking = NO;
        options.enableNetworkBreadcrumbs = NO;
        options.enableNetworkTracking = NO;
        options.enableCaptureFailedRequests = NO;
        options.enableAppHangTracking = NO;
        options.enableMetricKit = NO;
        options.tracesSampleRate = @0;
        options.maxBreadcrumbs = 150;
        options.enableLogs = logsEnabled;
        options.beforeSend = ^SentryEvent *_Nullable(SentryEvent *event) {
            return SpliceKit_runtimeBeforeSend(event);
        };
        options.beforeSendLog = ^SentryLog *_Nullable(SentryLog *log) {
            return SpliceKit_runtimeBeforeSendLog(log);
        };
        options.onLastRunStatusDetermined = ^(enum SentryLastRunStatus status, SentryEvent * _Nullable crashEvent) {
            if (status == SentryLastRunStatusDidCrash) {
                crashedLastRun = YES;
                if (crashEvent.message.message.length > 0) {
                    crashSummary = @{@"message": SpliceKit_sentryScrubString(crashEvent.message.message)};
                }
            }
        };
    }];

    sRuntimeEnabled = [SentrySDK isEnabled];
    sRuntimeLogsEnabled = sRuntimeEnabled && logsEnabled;
    if (!sRuntimeEnabled) {
        SpliceKit_log(@"Sentry runtime failed to start");
        return;
    }

    [SentrySDK configureScope:^(SentryScope *scope) {
        [scope setTagValue:@"runtime" forKey:@"component"];
        [scope setTagValue:@"Final Cut Pro" forKey:@"host_app"];
        [scope setTagValue:@"true" forKey:@"splicekit_loaded"];
        [scope setTagValue:[NSString stringWithUTF8String:SPLICEKIT_VERSION] forKey:@"splicekit_version"];
        [scope setTagValue:sRuntimeLaunchPhase forKey:@"startup_phase"];
        NSDictionary *fcpInfo = [[NSBundle mainBundle] infoDictionary];
        NSString *fcpVersion = [NSString stringWithFormat:@"%@ (%@)",
                                fcpInfo[@"CFBundleShortVersionString"] ?: @"?",
                                fcpInfo[@"CFBundleVersion"] ?: @"?"];
        [scope setTagValue:SpliceKit_sentryScrubString(fcpVersion) forKey:@"fcp_version"];
        [scope setEnvironment:environment];
    }];

    if (crashedLastRun) {
        NSMutableDictionary *data = [NSMutableDictionary dictionary];
        NSString *tail = SpliceKit_runtimeLogTail(@"splicekit.previous.log", 4000);
        if (tail.length > 0) {
            data[@"previous_log_tail"] = tail;
        }
        if (crashSummary.count > 0) {
            data[@"previous_crash_summary"] = crashSummary;
        }
        SpliceKit_sentryCaptureMessage(@"SpliceKit detected that Final Cut Pro crashed on the previous run",
                                       @"runtime.last_run_crash",
                                       data);
    }

    SpliceKit_log(@"Sentry runtime enabled (%@)", environment);
}
