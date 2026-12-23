//
//  SpliceKitTimelineEdit.h
//  SpliceKit - Builds timeline objects in place, without a temporary project or the pasteboard.
//

#ifndef SpliceKitTimelineEdit_h
#define SpliceKitTimelineEdit_h

#import "SpliceKit.h"
#import <CoreMedia/CoreMedia.h>

/// Runs `edit` on the main thread as one native edit and one undo step named `name`.
/// `root` is the collection open in the timeline; times passed to it are in its space.
/// `edit` returns nil to commit. An error string or an exception rolls every change back.
/// Returns nil on success, otherwise the error. Never run the run loop inside `edit`.
NSString *SpliceKit_performTimelineEdit(NSString *name, NSString *(^edit)(id timeline, id sequence, id root));

/// Connects `item` above the primary storyline at `start`. Final Cut Pro adds a gap when
/// `start` is past the end. Call inside SpliceKit_performTimelineEdit. Returns an error or nil.
NSString *SpliceKit_connectTimelineItem(id sequence, id root, id item, CMTime start);

/// The native name (ITT, SRT or CEA608) for a caption format such as "iTT" or "CEA-608",
/// or nil when Final Cut Pro does not support it.
NSString *SpliceKit_captionFormatName(NSString *format);

/// Creates a caption and connects it at `start`. `format` comes from SpliceKit_captionFormatName.
/// Call inside SpliceKit_performTimelineEdit. Returns an error or nil.
NSString *SpliceKit_addCaption(id sequence, id root, NSString *text, CMTime start, CMTime duration,
                               NSString *format, NSString *language);

/// A title for the Motion template whose effect ID contains `templateName`, with its document loaded,
/// so its text and channels can be set at once. Set them, then call SpliceKit_copyTitle for each title.
/// Returns nil when the template is missing.
id SpliceKit_newTitlePrototype(NSString *templateName, CMTime frameDuration);

/// A copy of `prototype`, with its current text and saved channels, that lasts `duration`.
id SpliceKit_copyTitle(id prototype, CMTime duration);

/// Stores a changed channel (and the channels inside it) in its Motion effect.
/// Without this, copies and the saved library keep the template's value.
BOOL SpliceKit_saveMotionChannel(id effect, id channel);

/// The project itself for `item`, which may be a library reference clip to it.
id SpliceKit_projectSequence(id item);

#endif
