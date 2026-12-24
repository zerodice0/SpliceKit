//
//  SpliceKitSectionsBarViewMenu.m
//  Finds sections for the context menu and applies its editing actions.
//

#import "SpliceKitSectionsBarInternal.h"

@implementation SpliceKitSectionsBarView (Menu)

- (SpliceKitSection *)sectionAtPoint:(NSPoint)point {
    for (SpliceKitSection *sec in _sections) {
        CGFloat x1 = [self xForTime:sec.startTime];
        CGFloat x2 = [self xForTime:sec.endTime];
        if (point.x >= x1 && point.x <= x2) return sec;
    }
    return nil;
}

- (void)changeColor:(NSMenuItem *)sender {
    if (!_clickedSection) return;
    _clickedSection.color = sender.representedObject;
    [self rebuildLayers];
    [self saveSections];
    SpliceKit_log(@"[Sections] Changed '%@' color", _clickedSection.label);
}

- (void)renameSection:(NSMenuItem *)sender {
    SpliceKitSection *section = _clickedSection;
    if (!section) return;
    SpliceKit_executeOnMainThreadAsync(^{
        if ([self->_sections indexOfObjectIdenticalTo:section] == NSNotFound) return;
        NSAlert *alert = [[NSAlert alloc] init];
        alert.messageText = @"Rename Section";
        alert.informativeText = @"Enter a new name for this section:";
        [alert addButtonWithTitle:@"OK"];
        [alert addButtonWithTitle:@"Cancel"];
        NSTextField *input = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 0, 200, 24)];
        input.stringValue = section.label;
        alert.accessoryView = input;
        [alert layout];
        [alert.window makeFirstResponder:input];
        [input selectText:nil];
        if ([alert runModal] == NSAlertFirstButtonReturn) {
            NSString *newName = input.stringValue;
            if (newName.length > 0 && [self->_sections indexOfObjectIdenticalTo:section] != NSNotFound) {
                section.label = newName;
                [self rebuildLayers];
                [self saveSections];
                SpliceKit_log(@"[Sections] Renamed to '%@'", newName);
            }
        }
    });
}

- (void)removeSection:(NSMenuItem *)sender {
    if (!_clickedSection) return;
    SpliceKit_log(@"[Sections] Removed '%@'", _clickedSection.label);
    [_sections removeObject:_clickedSection];
    _clickedSection = nil;
    [self closeGaps];
    [self rebuildLayers];
    [self saveSections];
}

- (void)addSectionAtClick:(NSMenuItem *)sender {
    // New sections always snap to the end of the last existing section
    // (or start at 0 if no sections exist). Default duration is 10 seconds.
    double snapStart = 0;
    double snapEnd = 10.0;

    if (_sections.count > 0) {
        // Sort and find the end of the last section
        [_sections sortUsingComparator:^NSComparisonResult(SpliceKitSection *a, SpliceKitSection *b) {
            return a.startTime < b.startTime ? NSOrderedAscending : NSOrderedDescending;
        }];
        snapStart = _sections.lastObject.endTime;
        snapEnd = snapStart + 10.0;
    }

    SpliceKit_executeOnMainThreadAsync(^{
        NSAlert *alert = [[NSAlert alloc] init];
        alert.messageText = @"Add Section";
        alert.informativeText = [NSString stringWithFormat:
            @"New section: %.1fs – %.1fs\nEnter a label:", snapStart, snapEnd];
        [alert addButtonWithTitle:@"OK"];
        [alert addButtonWithTitle:@"Cancel"];
        NSTextField *input = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 0, 200, 24)];
        input.stringValue = @"New Section";
        alert.accessoryView = input;
        [alert layout];
        [alert.window makeFirstResponder:input];
        [input selectText:nil];
        if ([alert runModal] == NSAlertFirstButtonReturn) {
            NSString *name = input.stringValue;
            if (name.length == 0) name = @"Section";

            SpliceKitSection *sec = [[SpliceKitSection alloc] init];
            sec.label = name;
            sec.startTime = snapStart;
            sec.endTime = snapEnd;
            sec.color = [SpliceKitSection defaultColorForLabel:name];
            sec.sectionId = [[NSUUID UUID] UUIDString];

            [self->_sections addObject:sec];
            [self->_sections sortUsingComparator:^NSComparisonResult(SpliceKitSection *a, SpliceKitSection *b) {
                return a.startTime < b.startTime ? NSOrderedAscending : NSOrderedDescending;
            }];
            [self closeGaps];
            [self rebuildLayers];
            [self saveSections];
            SpliceKit_log(@"[Sections] Added '%@' at %.1f-%.1fs (snapped)", name, snapStart, snapEnd);
        }
    });
}

- (void)removeAllSections:(NSMenuItem *)sender {
    [_sections removeAllObjects];
    [self rebuildLayers];
    [self saveSections];
    SpliceKit_log(@"[Sections] Removed all sections");
}

@end
