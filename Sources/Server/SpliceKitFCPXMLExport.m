//
//  SpliceKitFCPXMLExport.m
//  Exports FCPXML for the active timeline.
//

#import "SpliceKitServerInternal.h"
#import "SpliceKitBatchExportInternal.h"
#include <string.h>

#pragma mark - Export FCPXML Programmatically
@protocol SpliceKit_XMLDefaultsOptions
- (instancetype)initWithUserDefaults;
@end

static void SpliceKit_skipXMLExportSheet(__unused id self, __unused SEL cmd) {}

// Progress callbacks can load the window even when showProgressWindow is skipped.
static id SpliceKit_noXMLExportProgressController(__unused id self, __unused SEL cmd) {
    return nil;
}

static Method SpliceKit_XMLExportMethod(Class cls, SEL selector, char result, const char *args) {
    Method method = cls ? class_getInstanceMethod(cls, selector) : NULL;
    if (!method || method_getNumberOfArguments(method) != strlen(args) + 2) return NULL;

    char type[8];
    method_getReturnType(method, type, sizeof(type));
    if (type[0] != result && !(result == 'B' && type[0] == 'c')) return NULL;
    for (unsigned int i = 0; args[i]; i++) {
        method_getArgumentType(method, i + 2, type, sizeof(type));
        if (type[0] != args[i]) return NULL;
    }
    return method;
}

static Class SpliceKit_XMLExportDelegateClass(void) {
    static Class quietClass;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Class base = objc_getClass("FFXMLTranslationTaskDelegate");
        SEL show = @selector(showProgressWindow);
        SEL hide = @selector(hideProgressWindow);
        SEL controller = @selector(progressController);
        Method showMethod = SpliceKit_XMLExportMethod(base, show, 'v', "");
        Method hideMethod = SpliceKit_XMLExportMethod(base, hide, 'v', "");
        Method controllerMethod = SpliceKit_XMLExportMethod(base, controller, '@', "");
        if (!showMethod || !hideMethod || !controllerMethod ||
            !SpliceKit_XMLExportMethod(base, @selector(initWithTask:), '@', "i")) return;

        Class cls = objc_allocateClassPair(base, "SpliceKitXMLExportDelegate", 0);
        if (!cls) return;
        if (!class_addMethod(cls, show, (IMP)SpliceKit_skipXMLExportSheet, method_getTypeEncoding(showMethod)) ||
            !class_addMethod(cls, hide, (IMP)SpliceKit_skipXMLExportSheet, method_getTypeEncoding(hideMethod)) ||
            !class_addMethod(cls, controller, (IMP)SpliceKit_noXMLExportProgressController,
                             method_getTypeEncoding(controllerMethod))) {
            objc_disposeClassPair(cls);
            return;
        }
        objc_registerClassPair(cls);
        quietClass = cls;
    });
    return quietClass;
}

static BOOL SpliceKit_XMLExportToFile(id task, SEL exportSel, NSURL *url, id options) {
    SEL quietExport = @selector(exportToFile:withOptions:taskDelegate:);
    if ([url.pathExtension.lowercaseString isEqualToString:@"fcpxml"] &&
        [task respondsToSelector:quietExport] &&
        SpliceKit_XMLExportMethod(object_getClass(task), quietExport, 'B', "@@@") &&
        SpliceKit_XMLExportMethod(object_getClass(task), @selector(newXMLDataWithOptions:taskDelegate:), '@', "@@")) {
        Class cls = SpliceKit_XMLExportDelegateClass();
        // Flexo uses task kind 1 for export. Leave serialization and safe-save to Flexo.
        typedef id (*Init)(id NS_RELEASES_ARGUMENT, SEL, int) NS_RETURNS_RETAINED;
        id delegate = cls ? ((Init)objc_msgSend)([cls alloc], @selector(initWithTask:), 1) : nil;
        if (delegate) {
            return ((BOOL (*)(id, SEL, id, id, id))objc_msgSend)(task, quietExport, url, options, delegate);
        }
    }
    return ((BOOL (*)(id, SEL, id, id))objc_msgSend)(task, exportSel, url, options);
}

NSDictionary *SpliceKit_handleFCPXMLExport(NSDictionary *params) {
    NSString *outputPath = SpliceKit_jsonString(params[@"path"] ?: @"/tmp/splicekit_export.fcpxml");
    if (!outputPath.length) return @{@"error": @"path must be a non-empty string"};

    __block NSDictionary *result = nil;

    SpliceKit_executeOnMainThread(^{
        NSString *busy = SpliceKit_exportBusyError();
        if (busy) { result = @{@"error": busy}; return; }
        @try {
            // Use the same safe export path as FCP's own exportXML: action:
            //   1. Get the active sequence
            //   2. FFLibrary.eventClipForSequence: → get the event clip
            //   3. FFXMLTranslationTask.translationTaskForClips: → create export task
            //   4. task.exportToFile:withOptions: → write directly to file
            //
            // This uses FFXMLTranslationEventClipsExporter which only serializes the
            // sequence/clips, avoiding the whole-document crash in FFXMLExporter.

            id timeline = SpliceKit_getActiveTimelineModule();
            if (!timeline) {
                result = @{@"error": @"No active timeline module"};
                return;
            }

            id sequence = nil;
            if ([timeline respondsToSelector:@selector(sequence)]) {
                sequence = ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence));
            }
            if (!sequence) {
                result = @{@"error": @"No sequence in timeline"};
                return;
            }

            // Step 1: Get the event clip for this sequence
            Class ffLibrary = objc_getClass("FFLibrary");
            if (!ffLibrary) {
                result = @{@"error": @"FFLibrary class not found"};
                return;
            }

            SEL eventClipSel = NSSelectorFromString(@"eventClipForSequence:");
            if (![ffLibrary respondsToSelector:eventClipSel]) {
                result = @{@"error": @"FFLibrary does not respond to eventClipForSequence:"};
                return;
            }

            id eventClip = ((id (*)(id, SEL, id))objc_msgSend)((id)ffLibrary, eventClipSel, sequence);
            if (!eventClip) {
                // eventClipForSequence: returns nil if the sequence IS the event clip
                // (happens for top-level sequences). Fall back to the sequence itself.
                eventClip = sequence;
            }

            // Step 2: Create translation task for export
            Class taskClass = objc_getClass("FFXMLTranslationTask");
            if (!taskClass) {
                result = @{@"error": @"FFXMLTranslationTask class not found"};
                return;
            }

            SEL taskForClipsSel = NSSelectorFromString(@"translationTaskForClips:");
            if (![taskClass respondsToSelector:taskForClipsSel]) {
                result = @{@"error": @"translationTaskForClips: not available"};
                return;
            }

            NSArray *clips = @[eventClip];
            id task = ((id (*)(id, SEL, id))objc_msgSend)((id)taskClass, taskForClipsSel, clips);
            if (!task) {
                result = @{@"error": @"Failed to create FFXMLTranslationTask"};
                return;
            }

            // Step 3: Create export options
            Class optionsClass = objc_getClass("FFXMLExportOptions");
            id options = nil;
            if (optionsClass) {
                if ([optionsClass instancesRespondToSelector:@selector(initWithUserDefaults)]) {
                    id<SpliceKit_XMLDefaultsOptions> allocatedOptions = [optionsClass alloc];
                    options = [allocatedOptions initWithUserDefaults];
                } else {
                    options = [[optionsClass alloc] init];
                }
            }

            // Step 4: Export to file
            NSURL *outURL = [NSURL fileURLWithPath:outputPath];
            SEL exportSel = NSSelectorFromString(@"exportToFile:withOptions:");
            if (![task respondsToSelector:exportSel]) {
                result = @{@"error": @"exportToFile:withOptions: not available on task"};
                return;
            }

            BOOL success = SpliceKit_XMLExportToFile(task, exportSel, outURL, options);

            // Check for error on the task
            NSError *taskError = nil;
            SEL errorSel = NSSelectorFromString(@"error");
            if ([task respondsToSelector:errorSel]) {
                taskError = ((id (*)(id, SEL))objc_msgSend)(task, errorSel);
            }

            if (!success || taskError) {
                NSString *errMsg = taskError ? [taskError localizedDescription] : @"Export returned false";
                result = @{@"error": [NSString stringWithFormat:@"Export failed: %@", errMsg]};
                return;
            }

            // NSFileManager would also read the bookmark key attribute, which blocks while
            // ScopedBookmarkAgent does not answer.
            NSNumber *fileSize = nil;
            [outURL getResourceValue:&fileSize forKey:NSURLFileSizeKey error:nil];

            result = @{
                @"status": @"ok",
                @"path": outputPath,
                @"bytes": fileSize ?: @0,
            };
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });

    return result;
}
