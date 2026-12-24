//
//  SpliceKitSentryInternal.h
//  Declares helpers shared by runtime telemetry and telemetry sanitization.
//

#ifndef SpliceKitSentryInternal_h
#define SpliceKitSentryInternal_h

#import "SpliceKitSentry.h"
#import "SpliceKit.h"
#import <Sentry/Sentry.h>
#import <dlfcn.h>
#import <os/lock.h>

#pragma GCC visibility push(hidden)

// SpliceKitSentrySanitization.m
NSString *SpliceKit_sentryScrubString(NSString *value);
id SpliceKit_sentryScrubObject(id value);
NSString *SpliceKit_runtimeLogTail(NSString *name, NSUInteger maxCharacters);
BOOL SpliceKit_eventTouchesSpliceKit(SentryEvent *event);
SentryLog *SpliceKit_runtimeBeforeSendLog(SentryLog *log);

#pragma GCC visibility pop

#endif
