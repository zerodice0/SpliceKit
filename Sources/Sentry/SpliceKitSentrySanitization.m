//
//  SpliceKitSentrySanitization.m
//  Scrubs telemetry and local log excerpts and detects SpliceKit frames in events.
//

#import "SpliceKitSentryInternal.h"

NSString *SpliceKit_sentryScrubString(NSString *value) {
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

id SpliceKit_sentryScrubObject(id value) {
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

NSString *SpliceKit_runtimeLogTail(NSString *name, NSUInteger maxCharacters) {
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

BOOL SpliceKit_eventTouchesSpliceKit(SentryEvent *event) {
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

SentryLog *SpliceKit_runtimeBeforeSendLog(SentryLog *log) {
    if (log.body.length > 0) {
        log.body = SpliceKit_sentryScrubString(log.body);
    }
    return log;
}
