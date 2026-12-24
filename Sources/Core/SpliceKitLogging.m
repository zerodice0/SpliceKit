//
//  SpliceKitLogging.m
//  Writes logs, captures fatal crashes, and records swizzle results and startup diagnostics.
//

#import "SpliceKitInternal.h"

#pragma mark - Logging
//
// We log to both NSLog (shows up in Console.app) and a file on disk.
// The file is invaluable for debugging crashes that happened while you
// weren't looking at Console — just `cat ~/Library/Logs/SpliceKit/splicekit.log`.
//
enum { SKLogIdle, SKLogBusy, SKLogCrashed };
_Static_assert(ATOMIC_INT_LOCK_FREE == 2, "Fatal log flushing requires lock-free atomics");

static dispatch_queue_t sLogQueue;
static atomic_int sLogFD = -1;
static atomic_int sLogState = SKLogIdle;
static unsigned char sLogBuffer[64 * 1024];
static size_t sLogLength;
static BOOL sLogFlushScheduled; // Accessed only on sLogQueue.

// The queue serializes normal writers. The signal handler must not wait for
// that queue (or the interrupted writer), so it can only drain an idle buffer.
static BOOL SpliceKit_takeLogBuffer(void) {
    int expected = SKLogIdle;
    return atomic_compare_exchange_strong_explicit(&sLogState, &expected, SKLogBusy,
                                                   memory_order_acquire, memory_order_relaxed);
}

static void SpliceKit_releaseLogBuffer(void) {
    int expected = SKLogBusy;
    atomic_compare_exchange_strong_explicit(&sLogState, &expected, SKLogIdle,
                                            memory_order_release, memory_order_relaxed);
}

// Also called by the fatal signal handler: use only async-signal-safe I/O.
static void SpliceKit_writeLogBytes(int fd, const void *bytes, size_t length) {
    const unsigned char *cursor = bytes;
    while (length > 0) {
        ssize_t written = write(fd, cursor, length);
        if (written < 0 && errno == EINTR) continue;
        if (written <= 0) return;
        cursor += written;
        length -= (size_t)written;
    }
}

static void SpliceKit_syncLogFD(int fd) {
    while (fsync(fd) == -1 && errno == EINTR) {}
}

static void SpliceKit_drainLogBuffer(int fd) {
    SpliceKit_writeLogBytes(fd, sLogBuffer, sLogLength);
    sLogLength = 0;
}

static void SpliceKit_flushLogOnQueue(BOOL durable) {
    if (!SpliceKit_takeLogBuffer()) return;
    int fd = atomic_load_explicit(&sLogFD, memory_order_relaxed);
    SpliceKit_drainLogBuffer(fd);
    if (durable) SpliceKit_syncLogFD(fd);
    SpliceKit_releaseLogBuffer();
}

static void SpliceKit_flushLogSynchronously(BOOL durable) {
    if (!sLogQueue) return;
    dispatch_sync(sLogQueue, ^{
        SpliceKit_flushLogOnQueue(durable);
    });
}

void SpliceKit_flushLog(void) {
    SpliceKit_flushLogSynchronously(NO);
}

static void SpliceKit_flushLogAtExit(void) {
    SpliceKit_flushLogSynchronously(YES);
}

static void SpliceKit_appendLogBytes(const void *bytes, size_t length) {
    if (!SpliceKit_takeLogBuffer()) return;
    int fd = atomic_load_explicit(&sLogFD, memory_order_relaxed);

    if (length > sizeof(sLogBuffer) - sLogLength) SpliceKit_drainLogBuffer(fd);
    if (length >= sizeof(sLogBuffer)) {
        SpliceKit_writeLogBytes(fd, bytes, length);
    } else {
        memcpy(sLogBuffer + sLogLength, bytes, length);
        sLogLength += length;
        if (sLogLength == sizeof(sLogBuffer)) SpliceKit_drainLogBuffer(fd);
    }

    BOOL needsFlush = sLogLength > 0;
    SpliceKit_releaseLogBuffer();
    if (needsFlush && !sLogFlushScheduled) {
        sLogFlushScheduled = YES;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 4), sLogQueue, ^{
            sLogFlushScheduled = NO;
            SpliceKit_flushLogOnQueue(NO);
        });
    }
}

static NSString *SpliceKit_logTimestamp(void) {
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);

    struct tm localTime;
    localtime_r(&ts.tv_sec, &localTime);

    char buffer[32];
    strftime(buffer, sizeof(buffer), "%H:%M:%S", &localTime);
    return [NSString stringWithFormat:@"%s.%03ld", buffer, ts.tv_nsec / 1000000L];
}

void SpliceKit_initLogging(void) {
    NSString *logDir = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Logs/SpliceKit"];
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm createDirectoryAtPath:logDir withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *logPath = [logDir stringByAppendingPathComponent:@"splicekit.log"];

    // Rotate: keep the previous launch's log so crash-on-startup is diagnosable.
    // splicekit.log -> splicekit.previous.log (overwrite), then start fresh.
    NSString *prevPath = [logDir stringByAppendingPathComponent:@"splicekit.previous.log"];
    [fm removeItemAtPath:prevPath error:nil];
    [fm moveItemAtPath:logPath toPath:prevPath error:nil];

    int fd = open(logPath.fileSystemRepresentation, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0666);
    if (fd < 0) {
        int error = errno;
        NSLog(@"[SpliceKit] Could not open log file %@: %s", logPath, strerror(error));
        return;
    }
    atomic_store_explicit(&sLogFD, fd, memory_order_relaxed);
    sLogQueue = dispatch_queue_create("com.splicekit.log", DISPATCH_QUEUE_SERIAL);

    [[NSNotificationCenter defaultCenter]
        addObserverForName:NSApplicationWillTerminateNotification
        object:nil queue:nil usingBlock:^(__unused NSNotification *note) {
            SpliceKit_flushLogAtExit();
        }];
    // Other termination observers may log after ours has run.
    atexit(SpliceKit_flushLogAtExit);
}

void SpliceKit_log(NSString *format, ...) {
    va_list args;
    va_start(args, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);

    BOOL includeThreadInfo = [[NSUserDefaults standardUserDefaults] boolForKey:@"LogThread"];
    NSString *threadLabel = @"";
    if (includeThreadInfo) {
        NSThread *thread = [NSThread currentThread];
        NSString *name = thread.isMainThread ? @"main" : thread.name;
        if (name.length == 0) {
            name = [NSString stringWithFormat:@"%p", thread];
        }
        threadLabel = [NSString stringWithFormat:@"[%@] ", name];
    }

    NSString *consolePrefix = threadLabel.length
        ? [NSString stringWithFormat:@"[SpliceKit] %@", threadLabel]
        : @"[SpliceKit] ";
    NSLog(@"%@%@", consolePrefix, message);

    if (sLogQueue) {
        NSString *timestamp = SpliceKit_logTimestamp();
        NSString *line = [NSString stringWithFormat:@"[%@] [SpliceKit] %@%@\n",
                          timestamp, threadLabel, message];
        NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
        if (data.length > 0) {
            // Synchronous submission keeps a burst from piling up retained
            // lines on the queue. Most submissions just copy into the buffer.
            dispatch_sync(sLogQueue, ^{
                SpliceKit_appendLogBytes(data.bytes, data.length);
            });
        }
    }

    SpliceKit_sentryAddBreadcrumb(@"splicekit.log", message, nil);
    SpliceKit_sentryLog(message, @"splicekit.log", nil);
}

#pragma mark - Startup Diagnostics
//
// Track swizzle results, capture crashes, and collect system info so that
// user bug reports include everything we need to diagnose remotely.
//

// Swizzle result tracker — records every swizzle attempt and outcome so
// bridge_status can report exactly which patches are active.
static NSMutableDictionary *sSwizzleResults = nil;

void SpliceKit_trackSwizzle(NSString *name, BOOL success) {
    if (!sSwizzleResults) {
        sSwizzleResults = [NSMutableDictionary new];
    }
    sSwizzleResults[name] = @(success);
}

NSDictionary *SpliceKit_getSwizzleResults(void) {
    return sSwizzleResults ? [sSwizzleResults copy] : @{};
}

static NSString *SpliceKit_swizzleStateDescription(NSString *name) {
    NSNumber *value = sSwizzleResults[name];
    if (!value) return @"unset";
    return value.boolValue ? @"YES" : @"NO";
}

void SpliceKit_logCloudContentGuardSummary(NSString *phase) {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    BOOL firstLaunchDone = [defaults boolForKey:@"CloudContentFirstLaunchCompleted"];
    BOOL cloudContentDisabled = [defaults boolForKey:@"FFCloudContentDisabled"];
    SpliceKit_log(@"CloudContent guard (%@): firstLaunch=%@ disabled=%@ featureFlag=%@ firstLaunchFlag=%@ catalogUpdate=%@ catalogEnabled=%@ catalogSubscription=%@ activeListener=%@ helper=%@ helperCompletion=%@",
                  phase,
                  firstLaunchDone ? @"YES" : @"NO",
                  cloudContentDisabled ? @"YES" : @"NO",
                  SpliceKit_swizzleStateDescription(@"CloudContentFeatureFlag.isEnabled"),
                  SpliceKit_swizzleStateDescription(@"CloudContentFeatureFlag.shouldShowFirstLaunchExperience"),
                  SpliceKit_swizzleStateDescription(@"CloudContentCatalog.updateCatalogAndRegistry"),
                  SpliceKit_swizzleStateDescription(@"CloudContentCatalog.isCloudContentEnabled"),
                  SpliceKit_swizzleStateDescription(@"CloudContentCatalog.isRunningSubscriptionApp"),
                  SpliceKit_swizzleStateDescription(@"CloudContentCatalog.activeListener"),
                  SpliceKit_swizzleStateDescription(@"CloudContentFirstLaunchHelper.setupAndPresent"),
                  SpliceKit_swizzleStateDescription(@"CloudContentFirstLaunchHelper.setupAndPresent(completion:)"));
}

// Global uncaught exception handler — logs the exception and full stack trace
// to the log file BEFORE the process terminates. Apple's crash reporter doesn't
// capture our log, so this is the last chance to write diagnostic info.
static NSUncaughtExceptionHandler *sPreviousExceptionHandler = nil;

static void SpliceKit_uncaughtExceptionHandler(NSException *exception) {
    SpliceKit_log(@"!!! UNCAUGHT EXCEPTION !!!");
    SpliceKit_log(@"Name: %@", exception.name);
    SpliceKit_log(@"Reason: %@", exception.reason);
    NSArray *symbols = [exception callStackSymbols];
    for (NSString *frame in symbols) {
        SpliceKit_log(@"  %@", frame);
    }
    SpliceKit_log(@"UserInfo: %@", exception.userInfo);

    SpliceKit_flushLogSynchronously(YES);

    // Forward to previous handler if one was installed
    if (sPreviousExceptionHandler) {
        sPreviousExceptionHandler(exception);
    }
}

#define SK_LOG_STRINGIFY_(value) #value
#define SK_LOG_STRINGIFY(value) SK_LOG_STRINGIFY_(value)
#define SK_LOG_FATAL_LINE(sig) "\n!!! FATAL SIGNAL: " #sig " (signal " SK_LOG_STRINGIFY(sig) ") !!!\n"

// Claim the log for the fatal signal without waiting for an interrupted writer.
static int SpliceKit_beginFatalLog(int sig) {
    int state = atomic_exchange_explicit(&sLogState, SKLogCrashed, memory_order_acq_rel);
    int fd = atomic_load_explicit(&sLogFD, memory_order_relaxed);
    if (fd < 0 || state == SKLogCrashed) return -1;

    if (state == SKLogIdle) SpliceKit_writeLogBytes(fd, sLogBuffer, sLogLength);
    const char *header = "\n!!! FATAL SIGNAL: UNKNOWN !!!\n";
    switch (sig) {
        case SIGTRAP: header = SK_LOG_FATAL_LINE(SIGTRAP); break;
        case SIGABRT: header = SK_LOG_FATAL_LINE(SIGABRT); break;
        case SIGSEGV: header = SK_LOG_FATAL_LINE(SIGSEGV); break;
        case SIGBUS:  header = SK_LOG_FATAL_LINE(SIGBUS);  break;
        case SIGFPE:  header = SK_LOG_FATAL_LINE(SIGFPE);  break;
        case SIGILL:  header = SK_LOG_FATAL_LINE(SIGILL);  break;
    }
    SpliceKit_writeLogBytes(fd, header, strlen(header));
    return fd;
}

void SpliceKit_flushLogOnFatalSignal(int sig) {
    int fd = SpliceKit_beginFatalLog(sig);
    if (fd >= 0) SpliceKit_syncLogFD(fd);
}

static void SpliceKit_signalHandler(int sig) {
    int fd = SpliceKit_beginFatalLog(sig);
    if (fd >= 0) {
        static const char stackHeader[] = "Stack trace:\n";
        SpliceKit_writeLogBytes(fd, stackHeader, sizeof(stackHeader) - 1);
        void *frames[64];
        backtrace_symbols_fd(frames, backtrace(frames, 64), fd);
        SpliceKit_syncLogFD(fd);
    }

    signal(sig, SIG_DFL);
    raise(sig);
}
#undef SK_LOG_FATAL_LINE
#undef SK_LOG_STRINGIFY
#undef SK_LOG_STRINGIFY_

void SpliceKit_installCrashHandlers(void) {
    sPreviousExceptionHandler = NSGetUncaughtExceptionHandler();
    NSSetUncaughtExceptionHandler(SpliceKit_uncaughtExceptionHandler);

    signal(SIGTRAP, SpliceKit_signalHandler);
    signal(SIGABRT, SpliceKit_signalHandler);
    signal(SIGSEGV, SpliceKit_signalHandler);
    signal(SIGBUS,  SpliceKit_signalHandler);
}

// Dump applied entitlements — critical for diagnosing signing issues
void SpliceKit_logEntitlements(void) {
    SecTaskRef task = SecTaskCreateFromSelf(kCFAllocatorDefault);
    if (!task) {
        SpliceKit_log(@"Entitlements: could not create SecTask");
        return;
    }

    // Check the specific entitlements we care about
    struct { const char *key; const char *label; } checks[] = {
        {"com.apple.security.app-sandbox",                        "sandbox"},
        {"com.apple.security.cs.disable-library-validation",      "no-lib-val"},
        {"com.apple.security.cs.allow-dyld-environment-variables","dyld-env"},
        {"com.apple.security.get-task-allow",                     "task-allow"},
        {"com.apple.developer.icloud-services",                   "icloud"},
    };

    NSMutableArray *parts = [NSMutableArray new];
    for (int i = 0; i < 5; i++) {
        CFTypeRef val = SecTaskCopyValueForEntitlement(
            task, (__bridge CFStringRef)@(checks[i].key), NULL);
        if (val) {
            [parts addObject:[NSString stringWithFormat:@"%s=%@",
                              checks[i].label, (__bridge id)val]];
            CFRelease(val);
        }
    }
    CFRelease(task);

    if (parts.count > 0) {
        SpliceKit_log(@"Entitlements: %@", [parts componentsJoinedByString:@", "]);
    } else {
        SpliceKit_log(@"Entitlements: none detected (unsigned or missing)");
    }
}

// Log all loaded Mach-O images from FCP's app bundle (not system frameworks)
// to identify which FCP frameworks are present — useful for version differences.
void SpliceKit_logLoadedFrameworks(void) {
    uint32_t count = _dyld_image_count();
    NSString *appPath = [[NSBundle mainBundle] bundlePath];
    NSMutableArray *fcpFrameworks = [NSMutableArray new];

    for (uint32_t i = 0; i < count; i++) {
        const char *name = _dyld_get_image_name(i);
        if (!name) continue;
        NSString *path = @(name);
        if ([path hasPrefix:appPath] && [path containsString:@".framework"]) {
            // Extract framework name from path
            NSString *fw = [[path lastPathComponent] stringByDeletingPathExtension];
            if (!fw) fw = [path lastPathComponent];
            [fcpFrameworks addObject:fw];
        }
    }

    [fcpFrameworks sortUsingSelector:@selector(compare:)];
    SpliceKit_log(@"FCP frameworks loaded (%lu): %@",
                  (unsigned long)fcpFrameworks.count,
                  [fcpFrameworks componentsJoinedByString:@", "]);
}
