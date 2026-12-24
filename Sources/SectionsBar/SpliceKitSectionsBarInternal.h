//
//  SpliceKitSectionsBarInternal.h
//  Private model and view declarations for the timeline sections bar.
//

#ifndef SpliceKitSectionsBarInternal_h
#define SpliceKitSectionsBarInternal_h

#import "SpliceKit.h"
#import <AppKit/AppKit.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <objc/message.h>

#pragma mark - Section Model
@interface SpliceKitSection : NSObject
@property (nonatomic, copy) NSString *label;
@property (nonatomic) double startTime;
@property (nonatomic) double endTime;
@property (nonatomic, strong) NSColor *color;
@property (nonatomic, copy) NSString *sectionId;
+ (instancetype)fromDict:(NSDictionary *)dict;
+ (NSColor *)colorFromDict:(NSDictionary *)dict;
+ (NSColor *)defaultColorForLabel:(NSString *)label;
@end

#pragma mark - Sections Bar View
static const CGFloat kSectionsBarHeight = 24.0;

typedef NS_ENUM(NSInteger, SBDragMode) {
    SBDragModeNone = 0,
    SBDragModeEdgeLeft,
    SBDragModeEdgeRight,
    SBDragModeMove,         // dragging the whole section
};

@interface SpliceKitSectionsBarView : NSView
@property (nonatomic, strong) NSMutableArray<SpliceKitSection *> *sections;
@property (nonatomic, weak) NSView *timelineView;  // FFProTimelineView
@property (nonatomic, weak) NSClipView *clipView;
@property (nonatomic) SpliceKitSection *clickedSection;
@property (nonatomic) SpliceKitSection *dragSection;     // section being dragged/resized
@property (nonatomic) SBDragMode dragMode;               // what kind of drag
@property (nonatomic) BOOL isDragging;
@property (nonatomic) double dragAnchorOffset;           // for move: offset from section start to click point
@property (nonatomic) NSUInteger dragInsertIndex;        // for move: where the dragged section will land
@property (nonatomic) CGFloat lastClickX;                // debug: last click X position
@property (nonatomic) CGFloat dragGhostX;                // for move: current mouse X for ghost drawing
@property (nonatomic, strong) SpliceKitSection *dragGhostSection; // copy of section being dragged (for ghost rendering)
+ (instancetype)shared;
- (void)updateFromTimeline;
@end

@interface SpliceKitSectionsBarView () {
    // Backing storage of properties that the categories read directly.
    NSMutableArray<SpliceKitSection *> *_sections;
    __weak NSView *_timelineView;
    __weak NSClipView *_clipView;
    double _dragAnchorOffset;
    SpliceKitSection *_dragGhostSection;
    CGFloat _dragGhostX;
    NSUInteger _dragInsertIndex;
    BOOL _isDragging;
    CGFloat _lastClickX;
    SpliceKitSection *_clickedSection;
}
- (void)startObserving;
- (void)stopObserving;
@end

@interface SpliceKitSectionsBarView (Layout)
- (void)rebuildLayers;
- (void)closeGaps;
- (double)timePerPixelSeconds;
- (CGFloat)xForTime:(double)seconds;
- (double)timeForX:(CGFloat)x;
- (NSPoint)localPointForEvent:(NSEvent *)event;
- (NSRect)screenRectForView:(NSView *)view;
- (void)spliceKit_drawSections;
@end

@interface SpliceKitSectionsBarView (Persistence)
- (void)setSectionsFromArray:(NSArray<NSDictionary *> *)arr;
- (NSArray<NSDictionary *> *)sectionsAsArray;
- (void)saveSections;
- (void)loadSections;
@end

@interface SpliceKitSectionsBarView (Menu)
- (SpliceKitSection *)sectionAtPoint:(NSPoint)point;
- (void)changeColor:(NSMenuItem *)sender;
- (void)renameSection:(NSMenuItem *)sender;
- (void)removeSection:(NSMenuItem *)sender;
- (void)addSectionAtClick:(NSMenuItem *)sender;
- (void)removeAllSections:(NSMenuItem *)sender;
@end

#endif
