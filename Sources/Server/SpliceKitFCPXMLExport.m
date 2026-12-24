//
//  SpliceKitFCPXMLExport.m
//  Exports FCPXML for the active timeline.
//

#import "SpliceKitServerInternal.h"
#import "SpliceKitBatchExportInternal.h"

#pragma mark - Export FCPXML Programmatically
@protocol SpliceKit_XMLDefaultsOptions
- (instancetype)initWithUserDefaults;
@end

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

            BOOL success = ((BOOL (*)(id, SEL, id, id))objc_msgSend)(
                task, exportSel, outURL, options);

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
