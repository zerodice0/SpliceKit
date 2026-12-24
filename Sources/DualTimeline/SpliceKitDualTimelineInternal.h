//
//  SpliceKitDualTimelineInternal.h
//  Private declarations shared by the dual timeline editor and window code.
//

#ifndef SpliceKitDualTimelineInternal_h
#define SpliceKitDualTimelineInternal_h

#import "SpliceKit.h"
#import <AppKit/AppKit.h>
#import <objc/message.h>

#pragma GCC visibility push(hidden)

// SpliceKitDualTimeline.m
extern NSString * const kSpliceKitDualEditorContainerID;
extern __weak id sFocusedEditorContainer;
id SpliceKit_dualTimelineAppController(void);
NSString *SpliceKit_dualTimelineIdentifierForContainer(id container);
id SpliceKit_dualTimelineEditorModuleForContainer(id container);
id SpliceKit_dualTimelineTimelineModuleForContainer(id container);
id SpliceKit_dualTimelineWindowForContainer(id container);
id SpliceKit_dualTimelineLookupInstalledContainer(NSString *identifier);
void SpliceKit_dualTimelineSetFocusedContainer(id container, BOOL rebindEditorState);

// SpliceKitDualTimelineWindow.m
extern IMP sOriginalWindowModuleShouldSaveToLayout;
extern IMP sOriginalLayoutManagerExistingModuleFromLayout;
BOOL SpliceKit_dualTimelineSwizzledWindowModuleShouldSaveToLayout(id self, SEL _cmd);
id SpliceKit_dualTimelineSwizzledExistingModuleFromLayoutDictionary(id self, SEL _cmd, id layoutDictionary);
NSDictionary *SpliceKit_dualTimelineContainerInfo(id container, NSString *paneName);
BOOL SpliceKit_dualTimelineWindowModuleIsSecondary(id windowModule);
void SpliceKit_dualTimelineFocusWindowForContainer(id container);

// SpliceKitDualTimelineWindowPanels.m
extern IMP sOriginalEditorContainerViewDidLoad;
extern IMP sOriginalMediaBrowserViewMinSize;
extern IMP sOriginalContentBrowserConstrainWidth;
extern IMP sOriginalContentBrowserViewDidLoad;
extern __weak id sSecondaryContentBrowserModule;
void SpliceKit_dualTimelineRelaxOuterBrowserWidthConstraintsForContainer(id container);
void SpliceKit_dualTimelineRelaxBrowserWidthConstraintsForContainer(id container);
double SpliceKit_dualTimelineSwizzledContentBrowserConstrainWidth(id self, SEL _cmd, double proposedWidth);
void SpliceKit_dualTimelineSwizzledContentBrowserViewDidLoad(id self, SEL _cmd);
void SpliceKit_dualTimelineSwizzledEditorContainerViewDidLoad(id self, SEL _cmd);
CGSize SpliceKit_dualTimelineSwizzledMediaBrowserViewMinSize(id self, SEL _cmd);

// SpliceKitDualTimelineWindowSequences.m
id SpliceKit_dualTimelineSourceContainerForParams(NSDictionary *params);
id SpliceKit_dualTimelineSequenceForEditor(id editorModule);
void SpliceKit_dualTimelineLoadSequenceIntoContainer(id container, id sequence);

// SpliceKitDualTimelineDragRouting.m
id SpliceKit_dualTimelineDragTimelineModuleForContainer(id container);
NSArray *SpliceKit_dualTimelineDragSelectedItemsForTimeline(id timelineModule);
NSArray *SpliceKit_dualTimelineDragItemsForHandler(id handler);
BOOL SpliceKit_dualTimelineShouldPromoteDrag(id handler,
    id timelineView,
    CGPoint currentPoint,
    id *outSourceContainer,
    id *outTargetContainer);

#pragma GCC visibility pop

#endif
