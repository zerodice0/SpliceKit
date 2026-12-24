//
//  SpliceKitURLImportTools.m
//  Locates the external download and media tools used by URL import.
//

#import "SpliceKitURLImportInternal.h"
#import <poll.h>
#import <signal.h>

NSData *SpliceKitURLImportRunTool(NSString *path, NSArray<NSString *> *arguments,
                                NSTimeInterval timeout, BOOL timeoutOnIdle, SpliceKitURLImportJob *job,
                                void (^consumeOutput)(NSData *), NSString **outError) {
    if ([NSThread isMainThread] || job.cancelled) {
        if (outError) *outError = job.cancelled ? @"URL import was cancelled."
                                               : @"Media tools must run off the main thread.";
        return nil;
    }

    NSTask *task = [[NSTask alloc] init];
    task.executableURL = [NSURL fileURLWithPath:path];
    task.arguments = arguments;
    task.standardInput = [NSFileHandle fileHandleWithNullDevice];
    NSPipe *pipe = [NSPipe pipe];
    task.standardOutput = pipe;
    task.standardError = pipe;

    NSFileHandle *reader = pipe.fileHandleForReading;
    struct pollfd input = { .fd = reader.fileDescriptor, .events = POLLIN };
    if (fcntl(input.fd, F_SETFL, O_NONBLOCK) < 0) {
        if (outError) *outError = @(strerror(errno));
        return nil;
    }

    NSMutableData *output = [NSMutableData data];
    NSProcessInfo *clock = [NSProcessInfo processInfo];
    NSTimeInterval deadline = clock.systemUptime + timeout;
    NSString *failure = nil;
    BOOL launched = NO;
    @try {
        NSError *launchError = nil;
        launched = [task launchAndReturnError:&launchError];
        if (!launched) {
            failure = launchError.localizedDescription ?: @"Could not launch media tool.";
        } else {
            // A descendant can keep the pipe open after NSTask's child exits.
            // Drain available data, but never wait for EOF or a run loop.
            char buffer[16384];
            NSTimeInterval drainDeadline = 0;
            for (;;) {
                NSTimeInterval now = clock.systemUptime;
                BOOL exited = !task.running;
                if (job.cancelled || (!exited && now >= deadline)) {
                    failure = job.cancelled ? @"URL import was cancelled." :
                        [NSString stringWithFormat:@"%@ %@.", path.lastPathComponent,
                            timeoutOnIdle ? @"stopped making progress" : @"timed out"];
                    break;
                }
                if (exited && !drainDeadline) drainDeadline = now + 1;
                ssize_t count = input.fd >= 0 && (!exited || now < drainDeadline) ?
                    read(input.fd, buffer, sizeof(buffer)) : 0;
                if (count > 0) {
                    if (timeoutOnIdle) deadline = clock.systemUptime + timeout;
                    NSUInteger retained = MIN((NSUInteger)count, 2 * 1024 * 1024 - output.length);
                    if (retained > 0) [output appendBytes:buffer length:retained];
                    if (consumeOutput) {
                        @autoreleasepool {
                            consumeOutput([NSData dataWithBytes:buffer length:(NSUInteger)count]);
                        }
                    }
                    continue;
                }
                if (count == 0) input.fd = -1;
                else if (errno == EINTR) continue;
                else if (errno != EAGAIN && errno != EWOULDBLOCK) {
                    failure = @(strerror(errno));
                    break;
                }
                if (exited) {
                    if (task.terminationStatus != 0) {
                        NSString *log = SpliceKitURLImportTrimmedString(SpliceKitURLImportStringFromData(output));
                        failure = log.length > 0 ? log :
                            [NSString stringWithFormat:@"%@ exited with status %d.",
                                path.lastPathComponent, task.terminationStatus];
                    }
                    break;
                }
                poll(&input, 1, 100);
            }
        }
    } @catch (NSException *exception) {
        failure = exception.reason ?: @"Media tool failed.";
    } @finally {
        if (launched && task.running) {
            @try {
                [task terminate];
            } @catch (NSException *exception) {
                SpliceKit_log(@"[URLImport] Terminating %@: %@", path.lastPathComponent, exception.reason);
            }
            NSTimeInterval grace = clock.systemUptime + 1;
            while (task.running && clock.systemUptime < grace) poll(NULL, 0, 50);
            if (task.running) {
                pid_t pid = task.processIdentifier;
                if (pid > 0) kill(getpgid(pid) == pid ? -pid : pid, SIGKILL);
            }
        }
        [reader closeAndReturnError:NULL];
    }
    if (failure && outError) *outError = failure;
    return failure ? nil : output;
}

static NSString *SpliceKitURLImportToolsDirectory(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:@"Applications/SpliceKit/tools"];
}

static void SpliceKitURLImportAddExecutableCandidate(NSMutableOrderedSet<NSString *> *candidates,
                                                     NSString *path) {
    NSString *trimmed = [SpliceKitURLImportTrimmedString(path) stringByStandardizingPath];
    if (trimmed.length > 0) [candidates addObject:trimmed];
}

static NSString *SpliceKitURLImportExecutablePath(NSArray<NSString *> *candidates) {
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *path in candidates) {
        if ([fm isExecutableFileAtPath:path]) return path;
    }
    return nil;
}

static NSString *SpliceKitURLImportExecutablePathFromLoginShell(NSString *name) {
    NSString *trimmedName = SpliceKitURLImportTrimmedString(name);
    if (trimmedName.length == 0) return nil;

    NSFileManager *fm = [NSFileManager defaultManager];
    NSMutableOrderedSet<NSString *> *shells = [NSMutableOrderedSet orderedSet];
    NSString *preferredShell = [NSProcessInfo processInfo].environment[@"SHELL"];
    if (preferredShell.length && [fm isExecutableFileAtPath:preferredShell]) {
        [shells addObject:[preferredShell stringByStandardizingPath]];
    }
    for (NSString *candidate in @[@"/bin/zsh", @"/bin/bash", @"/bin/sh"]) {
        if ([fm isExecutableFileAtPath:candidate]) [shells addObject:candidate];
    }

    NSString *command = [NSString stringWithFormat:@"command -v %@ 2>/dev/null || which %@ 2>/dev/null",
                         trimmedName, trimmedName];
    for (NSString *shellPath in shells) {
        NSData *data = SpliceKitURLImportRunTool(shellPath, @[@"-lc", command], 3, NO, nil, nil, NULL);
        NSString *output = SpliceKitURLImportStringFromData(data);
        NSArray<NSString *> *lines = [output componentsSeparatedByCharactersInSet:
            [NSCharacterSet newlineCharacterSet]];
        for (NSString *line in lines) {
            NSString *resolved = [SpliceKitURLImportTrimmedString(line) stringByStandardizingPath];
            if (resolved.isAbsolutePath && [fm isExecutableFileAtPath:resolved]) return resolved;
        }
    }

    return nil;
}

static NSString *SpliceKitURLImportDependencyPath(NSString *toolName,
                                                  NSString *overrideEnvVar) {
    NSMutableOrderedSet<NSString *> *candidates = [NSMutableOrderedSet orderedSet];
    NSString *home = NSHomeDirectory();
    NSString *tools = SpliceKitURLImportToolsDirectory();

    SpliceKitURLImportAddExecutableCandidate(candidates,
        [NSProcessInfo processInfo].environment[overrideEnvVar]);
    SpliceKitURLImportAddExecutableCandidate(candidates,
        [tools stringByAppendingPathComponent:toolName]);

    NSString *processPath = [NSProcessInfo processInfo].environment[@"PATH"];
    for (NSString *directory in [processPath componentsSeparatedByString:@":"]) {
        NSString *trimmed = SpliceKitURLImportTrimmedString(directory);
        if (trimmed.length == 0) continue;
        SpliceKitURLImportAddExecutableCandidate(candidates,
            [trimmed stringByAppendingPathComponent:toolName]);
    }

    for (NSString *directory in @[
        [home stringByAppendingPathComponent:@".local/bin"],
        [home stringByAppendingPathComponent:@".pyenv/shims"],
        [home stringByAppendingPathComponent:@".asdf/shims"],
        [home stringByAppendingPathComponent:@".nix-profile/bin"],
        @"/nix/var/nix/profiles/default/bin",
        @"/opt/homebrew/bin",
        @"/usr/local/bin",
        @"/opt/local/bin",
        @"/usr/bin",
    ]) {
        SpliceKitURLImportAddExecutableCandidate(candidates,
            [directory stringByAppendingPathComponent:toolName]);
    }

    return SpliceKitURLImportExecutablePath(candidates.array) ?:
        SpliceKitURLImportExecutablePathFromLoginShell(toolName);
}

#define SK_TOOL_PATH(function, tool, override) \
    NSString *function(void) { \
        if ([NSThread isMainThread]) return nil; \
        static NSString *path; \
        static NSLock *lock; \
        static dispatch_once_t once; \
        dispatch_once(&once, ^{ lock = [[NSLock alloc] init]; }); \
        [lock lock]; \
        @try { \
            if (!path || ![[NSFileManager defaultManager] isExecutableFileAtPath:path]) { \
                path = SpliceKitURLImportDependencyPath(tool, override); \
            } \
            return path; \
        } @finally { \
            [lock unlock]; \
        } \
    }

SK_TOOL_PATH(SpliceKitURLImportYTDLPPath, @"yt-dlp", @"SPLICEKIT_YTDLP_PATH")
SK_TOOL_PATH(SpliceKitURLImportFFmpegPath, @"ffmpeg", @"SPLICEKIT_FFMPEG_PATH")
SK_TOOL_PATH(SpliceKitURLImportFFprobePath, @"ffprobe", @"SPLICEKIT_FFPROBE_PATH")
