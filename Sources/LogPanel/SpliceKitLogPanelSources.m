//
//  SpliceKitLogPanelSources.m
//  Reads the SpliceKit log file and streams and retains unified logs.
//

#import "SpliceKitLogPanelInternal.h"

static NSUInteger const kSKLogPanelMaxFileBytes = 250 * 1024;

static NSUInteger const kSKLogPanelMaxUnifiedLines = 2000;

NSString *SpliceKitLogPanel_logPath(void) {
    NSString *dir = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Logs/SpliceKit"];
    return [dir stringByAppendingPathComponent:@"splicekit.log"];
}

@implementation SpliceKitLogPanel (Sources)

- (NSString *)unifiedLogLevelString {
    switch (self.unifiedMode) {
        case SKLogPanelUnifiedModeErrors: return @"error";
        case SKLogPanelUnifiedModeImportant: return @"info";
        case SKLogPanelUnifiedModeBalanced:
        case SKLogPanelUnifiedModeVerbose:
            return @"debug";
    }
}

- (BOOL)lineMatchesUnifiedMode:(NSString *)line {
    if (!line.length) return NO;

    if (self.unifiedMode != SKLogPanelUnifiedModeErrors) {
        return YES;
    }

    SKLogLineKind kind = SpliceKitLogPanel_lineKind(line);
    if (kind == SKLogLineKindUnifiedError) return YES;

    return [line rangeOfString:@" error " options:NSCaseInsensitiveSearch].location != NSNotFound ||
           [line rangeOfString:@" fault " options:NSCaseInsensitiveSearch].location != NSNotFound ||
           [line rangeOfString:@" failed" options:NSCaseInsensitiveSearch].location != NSNotFound ||
           [line rangeOfString:@" exception" options:NSCaseInsensitiveSearch].location != NSNotFound ||
           [line rangeOfString:@" crash" options:NSCaseInsensitiveSearch].location != NSNotFound;
}

- (NSString *)unifiedLogPredicate {
    NSMutableString *predicate = [NSMutableString stringWithString:
        @"process == \"Final Cut Pro\" AND NOT(eventMessage CONTAINS[c] \"[SpliceKit]\")"];

    if (self.unifiedMode == SKLogPanelUnifiedModeBalanced ||
        self.unifiedMode == SKLogPanelUnifiedModeImportant) {
        [predicate appendString:@" AND subsystem != \"com.apple.defaults\""];
        [predicate appendString:@" AND subsystem != \"com.apple.xpc\""];
        [predicate appendString:@" AND NOT(eventMessage CONTAINS[c] \"found no value for key\")"];
        [predicate appendString:@" AND NOT(eventMessage CONTAINS[c] \"Latching animation\")"];
        [predicate appendString:@" AND NOT(subsystem == \"com.apple.AppKit\" AND "
         @"(category == \"Animation\" OR category == \"AutomaticTermination\"))"];
    }

    return predicate;
}

- (NSString *)unifiedHistoryText {
    if (!self.includeUnifiedLogs || self.unifiedLines.count == 0) return @"";
    NSMutableString *text = [NSMutableString string];
    for (NSString *line in self.unifiedLines) {
        if ([self lineMatchesUnifiedMode:line] &&
            [self lineMatchesFilter:line source:SKLogLineSourceUnified]) {
            [text appendString:line];
        }
    }
    return text;
}

- (NSString *)recentSpliceKitLogText {
    extern void SpliceKit_flushLog(void);
    SpliceKit_flushLog();

    self.readOffset = 0;
    NSFileHandle *handle = [NSFileHandle fileHandleForReadingAtPath:SpliceKitLogPanel_logPath()];
    if (!handle) return @"";

    unsigned long long fileSize = 0;
    NSData *data = nil;
    unsigned long long start = 0;
    if ([handle seekToEndReturningOffset:&fileSize error:nil] && fileSize > 0) {
        NSUInteger count = (NSUInteger)MIN(fileSize, kSKLogPanelMaxFileBytes);
        start = fileSize - count;
        if ([handle seekToOffset:start error:nil]) {
            data = [handle readDataUpToLength:count error:nil];
        }
    }
    [handle closeAndReturnError:nil];
    if (!data.length) return @"";
    // The writer may append while the panel reads. Only advance over our snapshot.
    self.readOffset = start + data.length;

    const unsigned char *bytes = data.bytes;
    NSUInteger length = data.length;
    if (start > 0) {
        NSUInteger firstLineEnd = 0;
        while (firstLineEnd < length && bytes[firstLineEnd] != '\n') firstLineEnd++;
        if (firstLineEnd + 1 < length) {
            bytes += firstLineEnd + 1;
            length -= firstLineEnd + 1;
        } else {
            // One oversized line may fill the entire window. Keep its tail,
            // dropping only any UTF-8 continuation bytes cut from their lead byte.
            while (length > 0 && (*bytes & 0xC0) == 0x80) {
                bytes++;
                length--;
            }
        }
    }

    NSString *text = [[NSString alloc] initWithBytes:bytes length:length encoding:NSUTF8StringEncoding];
    if (!text) text = [[NSString alloc] initWithBytes:bytes length:length encoding:NSISOLatin1StringEncoding];
    return text ?: @"";
}

- (void)startPolling {
    if (self.pollTimer) return;
    self.pollTimer = [NSTimer scheduledTimerWithTimeInterval:0.5
                                                      target:self
                                                    selector:@selector(pollLogFile:)
                                                    userInfo:nil
                                                     repeats:YES];
    [self.pollTimer fire];
}

- (void)stopPolling {
    [self.pollTimer invalidate];
    self.pollTimer = nil;
}

- (void)startUnifiedLogStream {
    if (!self.isVisible || !self.includeUnifiedLogs) return;
    if (self.unifiedLogTask) return;

    self.unifiedLogBuffer = [NSMutableData data];
    self.unifiedLogTask = [[NSTask alloc] init];
    self.unifiedLogTask.executableURL = [NSURL fileURLWithPath:@"/usr/bin/log"];
    self.unifiedLogTask.arguments = @[
        @"stream",
        @"--style", @"compact",
        @"--level", [self unifiedLogLevelString],
        @"--predicate", [self unifiedLogPredicate],
    ];

    self.unifiedLogPipe = [NSPipe pipe];
    self.unifiedLogTask.standardOutput = self.unifiedLogPipe;
    self.unifiedLogTask.standardError = self.unifiedLogPipe;

    __weak typeof(self) weakSelf = self;
    NSFileHandle *readHandle = self.unifiedLogPipe.fileHandleForReading;
    readHandle.readabilityHandler = ^(NSFileHandle *handle) {
        NSData *data = [handle availableData];
        if (data.length == 0) {
            handle.readabilityHandler = nil;
            return;
        }
        [weakSelf handleUnifiedLogChunk:data];
    };

    self.unifiedLogTask.terminationHandler = ^(__unused NSTask *task) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (weakSelf.unifiedLogPipe.fileHandleForReading == readHandle) {
                readHandle.readabilityHandler = nil;
            }
            weakSelf.unifiedLogTask = nil;
            weakSelf.unifiedLogPipe = nil;
            weakSelf.unifiedLogBuffer = nil;
        });
    };

    NSError *error = nil;
    if (![self.unifiedLogTask launchAndReturnError:&error]) {
        self.unifiedLogTask = nil;
        self.unifiedLogPipe = nil;
        self.unifiedLogBuffer = nil;
        [self enqueueDisplayedText:[NSString stringWithFormat:
            @"[%@] [Trace] Failed to start FCP unified log stream: %@\n",
            SpliceKitLogPanel_timestampString(),
            error.localizedDescription ?: @"unknown error"]
                      wantsScroll:YES];
        return;
    }

    [self enqueueDisplayedText:[NSString stringWithFormat:
        @"[%@] [Trace] Streaming live FCP unified logs (%@)\n",
        SpliceKitLogPanel_timestampString(), self.unifiedModeTitle]
                  wantsScroll:YES];
}

- (void)stopUnifiedLogStream {
    self.unifiedLogPipe.fileHandleForReading.readabilityHandler = nil;
    if (self.unifiedLogTask) {
        if (self.unifiedLogTask.running) [self.unifiedLogTask terminate];
        self.unifiedLogTask.terminationHandler = nil;
    }
    self.unifiedLogTask = nil;
    self.unifiedLogPipe = nil;
    self.unifiedLogBuffer = nil;
}

- (void)handleUnifiedLogChunk:(NSData *)data {
    if (data.length == 0 || !self.includeUnifiedLogs) return;

    @synchronized (self) {
        [self.unifiedLogBuffer appendData:data];
        NSMutableArray<NSString *> *lines = [NSMutableArray array];
        const char *bytes = self.unifiedLogBuffer.bytes;
        NSUInteger length = self.unifiedLogBuffer.length;
        NSUInteger start = 0;

        for (NSUInteger i = 0; i < length; i++) {
            if (bytes[i] != '\n') continue;
            NSData *lineData = [self.unifiedLogBuffer subdataWithRange:NSMakeRange(start, i - start)];
            NSString *line = [[NSString alloc] initWithData:lineData encoding:NSUTF8StringEncoding];
            if (!line) line = [[NSString alloc] initWithData:lineData encoding:NSISOLatin1StringEncoding];
            if (line.length > 0 &&
                ![line hasPrefix:@"Filtering the log data using"] &&
                ![line hasPrefix:@"Timestamp"]) {
                [lines addObject:line];
            }
            start = i + 1;
        }

        if (start > 0) {
            NSData *remaining = start < length
                ? [self.unifiedLogBuffer subdataWithRange:NSMakeRange(start, length - start)]
                : [NSData data];
            self.unifiedLogBuffer = [remaining mutableCopy];
        }

        if (lines.count == 0) return;
        NSMutableString *joined = [NSMutableString string];
        for (NSString *line in lines) {
            NSString *storedLine = [line stringByAppendingString:@"\n"];
            [self.unifiedLines addObject:storedLine];
            if (self.unifiedLines.count > kSKLogPanelMaxUnifiedLines) {
                [self.unifiedLines removeObjectAtIndex:0];
            }
            if ([self lineMatchesUnifiedMode:storedLine] &&
                [self lineMatchesFilter:storedLine source:SKLogLineSourceUnified]) {
                [joined appendString:storedLine];
            }
        }
        if (joined.length > 0) {
            [self enqueueDisplayedText:joined wantsScroll:YES];
        }
    }
}

- (void)pollLogFile:(__unused NSTimer *)timer {
    NSString *path = SpliceKitLogPanel_logPath();
    NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:path error:nil];
    if (!attrs) {
        self.readOffset = 0;
        if (self.includeSpliceKitLogs) [self rebuildDisplayedContent];
        return;
    }

    unsigned long long fileSize = [attrs fileSize];
    if (!self.includeSpliceKitLogs) {
        self.readOffset = fileSize;
        return;
    }
    if (fileSize < self.readOffset) {
        [self rebuildDisplayedContent];
        return;
    }
    if (fileSize == self.readOffset) return;

    NSFileHandle *handle = [NSFileHandle fileHandleForReadingAtPath:path];
    if (!handle) {
        [self rebuildDisplayedContent];
        return;
    }

    [handle seekToFileOffset:self.readOffset];
    NSData *delta = [handle readDataToEndOfFile];
    [handle closeFile];
    self.readOffset = fileSize;

    NSString *text = [[NSString alloc] initWithData:delta encoding:NSUTF8StringEncoding];
    if (!text) text = [[NSString alloc] initWithData:delta encoding:NSISOLatin1StringEncoding];
    if (!text.length) return;

    NSString *filtered = [self filteredTextFromString:text source:SKLogLineSourceSpliceKit];
    if (filtered.length > 0) {
        [self enqueueDisplayedText:filtered wantsScroll:YES];
    }
}

@end
