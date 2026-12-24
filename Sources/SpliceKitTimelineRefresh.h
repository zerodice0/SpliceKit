//
//  SpliceKitTimelineRefresh.h
//  Cuts the work Final Cut Pro repeats for the whole timeline after every edit.
//
//  Call everything here on the main thread.
//

#import <Foundation/Foundation.h>

void SpliceKit_installTimelineRefresh(void);
// Saved in the user defaults; on unless turned off. Off restores Final Cut Pro's own refresh.
void SpliceKit_setFastTimelineRefreshEnabled(BOOL enabled);
BOOL SpliceKit_isFastTimelineRefreshEnabled(void);

// Between these calls, edits change the project but the timeline view waits. The outermost end
// refreshes it once for all of them. Balance every begin with an end in @finally, and don't
// run the run loop or read the view's layout, selection hit targets or clip layers in between.
void SpliceKit_beginTimelineBurst(void);
void SpliceKit_endTimelineBurst(void);

// Between these calls, splits of clips in `container` don't resolve lane conflicts one by one.
// End resolves them once for all of the splits. It returns NO and sets `error` if that fails.
void SpliceKit_beginLaneConflictBatch(id container);
BOOL SpliceKit_endLaneConflictBatch(NSError **error);
