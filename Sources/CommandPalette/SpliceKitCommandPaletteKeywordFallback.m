//
//  SpliceKitCommandPaletteKeywordFallback.m
//  Maps natural-language keywords to actions when the AI engine is unavailable.
//

#import "SpliceKitCommandPaletteInternal.h"

static BOOL SpliceKitKeywordFallbackMatchTimeline(NSString *q, NSMutableArray *actions) {
    // ── Undo / Redo ──
    if ([q containsString:@"undo"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"undo"}];
    } else if ([q containsString:@"redo"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"redo"}];
    }
    // ── Playback ──
    else if ([q containsString:@"play"] || [q containsString:@"pause"] || [q containsString:@"stop"]) {
        [actions addObject:@{@"type": @"playback", @"action": @"playPause"}];
    } else if ([q containsString:@"beginning"] || [q containsString:@"start"] || [q containsString:@"rewind"]) {
        [actions addObject:@{@"type": @"playback", @"action": @"goToStart"}];
    } else if ([q containsString:@"go to the end"] || [q containsString:@"go to end"] || [q containsString:@"jump to end"]) {
        [actions addObject:@{@"type": @"playback", @"action": @"goToEnd"}];
    } else if ([q containsString:@"next frame"] || [q containsString:@"advance one frame"] || [q containsString:@"forward one frame"]) {
        [actions addObject:@{@"type": @"playback", @"action": @"nextFrame"}];
    } else if ([q containsString:@"previous frame"] || [q containsString:@"prev frame"] || [q containsString:@"back one frame"]) {
        [actions addObject:@{@"type": @"playback", @"action": @"prevFrame"}];
    } else if ([q containsString:@"10 frame"] || [q containsString:@"ten frame"]) {
        if ([q containsString:@"back"] || [q containsString:@"prev"]) {
            [actions addObject:@{@"type": @"playback", @"action": @"prevFrame10"}];
        } else {
            [actions addObject:@{@"type": @"playback", @"action": @"nextFrame10"}];
        }
    }
    // ── Blade / Cut ──
    else if ([q containsString:@"blade all"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"bladeAll"}];
    } else if ([q containsString:@"cut"] || [q containsString:@"split"] || [q containsString:@"blade"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"blade"}];
    }
    // ── Delete ──
    else if ([q containsString:@"replace"] && [q containsString:@"gap"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"replaceWithGap"}];
    } else if ([q containsString:@"join"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"joinClips"}];
    } else if ([q containsString:@"trim to playhead"] || [q containsString:@"trim to the playhead"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"trimToPlayhead"}];
    } else if ([q containsString:@"trim"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"trimToPlayhead"}];
    } else if ([q containsString:@"delete render"] || [q containsString:@"clear render"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"deleteRenderFiles"}];
    } else if ([q containsString:@"delete generated"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"deleteGeneratedFiles"}];
    } else if ([q containsString:@"delete"] || [q containsString:@"remove"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"delete"}];
    }
    // ── Transitions (by specific name) ──
    else if ([q containsString:@"cross dissolve"]) {
        [actions addObject:@{@"type": @"transition", @"name": @"Cross Dissolve"}];
    } else if ([q containsString:@"flow transition"] || [q containsString:@"add flow"] || [q containsString:@"apply flow"]) {
        [actions addObject:@{@"type": @"transition", @"name": @"Flow"}];
    } else if ([q containsString:@"wipe"]) {
        [actions addObject:@{@"type": @"transition", @"name": @"Wipe"}];
    } else if ([q containsString:@"push transition"]) {
        [actions addObject:@{@"type": @"transition", @"name": @"Push"}];
    } else if ([q containsString:@"spin transition"]) {
        [actions addObject:@{@"type": @"transition", @"name": @"Spin"}];
    } else if ([q containsString:@"page curl"]) {
        [actions addObject:@{@"type": @"transition", @"name": @"Page Curl"}];
    } else if ([q containsString:@"slide transition"]) {
        [actions addObject:@{@"type": @"transition", @"name": @"Slide"}];
    } else if ([q containsString:@"zoom transition"]) {
        [actions addObject:@{@"type": @"transition", @"name": @"Zoom"}];
    } else if ([q containsString:@"star transition"]) {
        [actions addObject:@{@"type": @"transition", @"name": @"Star"}];
    } else if ([q containsString:@"fade to"] || [q containsString:@"fade out"]) {
        [actions addObject:@{@"type": @"transition", @"name": @"Fade To Color"}];
    } else if ([q containsString:@"transition"] || [q containsString:@"dissolve"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"addTransition"}];
    }
    // ── Markers ──
    else if ([q containsString:@"marker"]) {
        if ([q containsString:@"remove all"] || [q containsString:@"delete all"]) {
            [actions addObject:@{@"type": @"timeline", @"action": @"selectAll"}];
            [actions addObject:@{@"type": @"timeline", @"action": @"deleteMarkersInSelection"}];
        } else if ([q containsString:@"chapter"]) {
            [actions addObject:@{@"type": @"timeline", @"action": @"addChapterMarker"}];
        } else if ([q containsString:@"todo"] || [q containsString:@"to-do"]) {
            [actions addObject:@{@"type": @"timeline", @"action": @"addTodoMarker"}];
        } else if ([q containsString:@"delete"] || [q containsString:@"remove"]) {
            [actions addObject:@{@"type": @"timeline", @"action": @"deleteMarker"}];
        } else if ([q containsString:@"next"]) {
            [actions addObject:@{@"type": @"timeline", @"action": @"nextMarker"}];
        } else if ([q containsString:@"previous"] || [q containsString:@"prev"]) {
            [actions addObject:@{@"type": @"timeline", @"action": @"previousMarker"}];
        } else {
            [actions addObject:@{@"type": @"timeline", @"action": @"addMarker"}];
        }
    } else {
        return NO;
    }
    return YES;
}

static BOOL SpliceKitKeywordFallbackMatchClipAdjustments(NSString *q, NSMutableArray *actions) {
    // ── Color correction ──
    if ([q containsString:@"color wheel"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"selectClipAtPlayhead"}];
        [actions addObject:@{@"type": @"timeline", @"action": @"addColorWheels"}];
    } else if ([q containsString:@"color curve"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"selectClipAtPlayhead"}];
        [actions addObject:@{@"type": @"timeline", @"action": @"addColorCurves"}];
    } else if ([q containsString:@"hue"] && [q containsString:@"sat"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"selectClipAtPlayhead"}];
        [actions addObject:@{@"type": @"timeline", @"action": @"addHueSaturation"}];
    } else if ([q containsString:@"enhance"] && ([q containsString:@"light"] || [q containsString:@"color"])) {
        [actions addObject:@{@"type": @"timeline", @"action": @"selectClipAtPlayhead"}];
        [actions addObject:@{@"type": @"timeline", @"action": @"addEnhanceLightAndColor"}];
    } else if ([q containsString:@"balance"] && [q containsString:@"color"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"selectClipAtPlayhead"}];
        [actions addObject:@{@"type": @"timeline", @"action": @"balanceColor"}];
    } else if ([q containsString:@"color"] || [q containsString:@"grade"] || [q containsString:@"correct"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"selectClipAtPlayhead"}];
        [actions addObject:@{@"type": @"timeline", @"action": @"addColorBoard"}];
    }
    // ── Speed ──
    else if ([q containsString:@"slow"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"selectClipAtPlayhead"}];
        if ([q containsString:@"10"]) {
            [actions addObject:@{@"type": @"timeline", @"action": @"retimeSlow10"}];
        } else if ([q containsString:@"25"] || [q containsString:@"quarter"]) {
            [actions addObject:@{@"type": @"timeline", @"action": @"retimeSlow25"}];
        } else {
            [actions addObject:@{@"type": @"timeline", @"action": @"retimeSlow50"}];
        }
    } else if ([q containsString:@"fast"] || [q containsString:@"speed up"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"selectClipAtPlayhead"}];
        if ([q containsString:@"20"]) {
            [actions addObject:@{@"type": @"timeline", @"action": @"retimeFast20x"}];
        } else if ([q containsString:@"8"]) {
            [actions addObject:@{@"type": @"timeline", @"action": @"retimeFast8x"}];
        } else if ([q containsString:@"4"]) {
            [actions addObject:@{@"type": @"timeline", @"action": @"retimeFast4x"}];
        } else {
            [actions addObject:@{@"type": @"timeline", @"action": @"retimeFast2x"}];
        }
    } else if ([q containsString:@"reverse"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"selectClipAtPlayhead"}];
        [actions addObject:@{@"type": @"timeline", @"action": @"retimeReverse"}];
    } else if ([q containsString:@"freeze"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"selectClipAtPlayhead"}];
        [actions addObject:@{@"type": @"timeline", @"action": @"freezeFrame"}];
    } else if ([q containsString:@"hold"] && [q containsString:@"frame"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"selectClipAtPlayhead"}];
        [actions addObject:@{@"type": @"timeline", @"action": @"retimeHold"}];
    } else if ([q containsString:@"normal speed"] || [q containsString:@"reset speed"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"selectClipAtPlayhead"}];
        [actions addObject:@{@"type": @"timeline", @"action": @"retimeNormal"}];
    } else if ([q containsString:@"blade speed"] || [q containsString:@"speed segment"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"retimeBladeSpeed"}];
    }
    // ── Titles ──
    else if ([q containsString:@"lower third"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"addBasicLowerThird"}];
    } else if ([q containsString:@"title"] || [q containsString:@"text overlay"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"addBasicTitle"}];
    }
    // ── Audio ──
    else if ([q containsString:@"volume up"] || [q containsString:@"louder"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"adjustVolumeUp"}];
    } else if ([q containsString:@"volume down"] || [q containsString:@"quieter"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"adjustVolumeDown"}];
    } else if ([q containsString:@"detach audio"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"selectClipAtPlayhead"}];
        [actions addObject:@{@"type": @"timeline", @"action": @"detachAudio"}];
    }
    // ── Selection & Organization ──
    else if ([q containsString:@"select all"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"selectAll"}];
    } else if ([q containsString:@"deselect"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"deselectAll"}];
    } else if ([q containsString:@"select"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"selectClipAtPlayhead"}];
    } else if ([q containsString:@"compound"] || [q containsString:@"nest"] || [q containsString:@"group"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"createCompoundClip"}];
    } else if ([q containsString:@"solo"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"solo"}];
    } else if ([q containsString:@"disable"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"disable"}];
    } else {
        return NO;
    }
    return YES;
}

static BOOL SpliceKitKeywordFallbackMatchWorkspaceAndTrim(NSString *q, NSMutableArray *actions) {
    // ── View ──
    if ([q containsString:@"zoom to fit"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"zoomToFit"}];
    } else if ([q containsString:@"zoom in"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"zoomIn"}];
    } else if ([q containsString:@"zoom out"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"zoomOut"}];
    } else if ([q containsString:@"snapping"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"toggleSnapping"}];
    } else if ([q containsString:@"render"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"renderAll"}];
    } else if ([q containsString:@"export"] || [q containsString:@"xml"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"exportXML"}];
    } else if ([q containsString:@"analyze"] || [q containsString:@"fix"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"analyzeAndFix"}];
    } else if ([q containsString:@"adjustment layer"] || [q containsString:@"adjustment clip"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"addAdjustmentClip"}];
    }
    // ── App ──
    else if ([q containsString:@"preference"] || [q containsString:@"settings"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"showPreferences"}];
    }
    // ── Trim ──
    else if ([q containsString:@"nudge"] || [q containsString:@"shift clip"]) {
        if ([q containsString:@"up"]) {
            [actions addObject:@{@"type": @"timeline", @"action": @"nudgeUp"}];
        } else if ([q containsString:@"down"]) {
            [actions addObject:@{@"type": @"timeline", @"action": @"nudgeDown"}];
        } else if ([q containsString:@"left"]) {
            [actions addObject:@{@"type": @"timeline", @"action": @"nudgeLeft"}];
        } else {
            [actions addObject:@{@"type": @"timeline", @"action": @"nudgeRight"}];
        }
    } else if ([q containsString:@"trim start"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"trimStart"}];
    } else if ([q containsString:@"trim end"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"trimEnd"}];
    } else if ([q containsString:@"extend edit"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"extendEditToPlayhead"}];
    } else if ([q containsString:@"roll edit"]) {
        if ([q containsString:@"left"]) {
            [actions addObject:@{@"type": @"timeline", @"action": @"rollEditLeft"}];
        } else {
            [actions addObject:@{@"type": @"timeline", @"action": @"rollEditRight"}];
        }
    } else if ([q containsString:@"slip"]) {
        if ([q containsString:@"left"]) {
            [actions addObject:@{@"type": @"timeline", @"action": @"slipLeft"}];
        } else {
            [actions addObject:@{@"type": @"timeline", @"action": @"slipRight"}];
        }
    }
    // ── Range / In-Out ──
    else if ([q containsString:@"mark in"] || [q containsString:@"in point"] || [q containsString:@"range start"] || [q containsString:@"set in"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"setRangeStart"}];
    } else if ([q containsString:@"mark out"] || [q containsString:@"out point"] || [q containsString:@"range end"] || [q containsString:@"set out"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"setRangeEnd"}];
    } else if ([q containsString:@"clear range"] || [q containsString:@"clear in"] || [q containsString:@"remove range"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"clearRange"}];
    } else {
        return NO;
    }
    return YES;
}

@implementation SpliceKitCommandPalette (KeywordFallback)

#pragma mark - Keyword Fallback (when AI unavailable)
- (NSArray<NSDictionary *> *)keywordFallback:(NSString *)query {
    NSString *q = [query lowercaseString];
    NSMutableArray *actions = [NSMutableArray array];

    // Stop at the first matching group, even when its rule adds no action.
    if (!(SpliceKitKeywordFallbackMatchTimeline(q, actions) ||
          SpliceKitKeywordFallbackMatchClipAdjustments(q, actions) ||
          SpliceKitKeywordFallbackMatchWorkspaceAndTrim(q, actions))) {
        SpliceKitKeywordFallbackAppendAdvancedActions(q, actions);
    }
    return actions;
}

@end
