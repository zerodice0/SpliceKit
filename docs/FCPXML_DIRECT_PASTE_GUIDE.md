# FCPXML Direct Paste — Technical Guide

> **Status**: Working, verified on FCP 13.0.1
> **Added**: April 2026, FCP 12.0, macOS Sequoia 15.4

---

## Problem

FCP's `pasteAnchored:` only handles native `proFFPasteboardUTI` clipboard data —
a binary `NSKeyedArchiver` plist containing serialized `FFPasteboardItem` objects.
When FCPXML is on the pasteboard (from `paste_fcpxml`, `generate_captions`, or
external tools), `pasteAnchored:` silently ignores it.

The caption system previously worked around this with a 6-step pipeline:
1. Build FCPXML with titles
2. Import via `FFXMLTranslationTask` → creates temp project
3. `loadEditorForSequence:` → switch to temp project
4. `selectAll:` + `copy:` → serialize to native clipboard
5. `loadEditorForSequence:` → switch back to user project
6. `pasteAnchored:` → paste native data

This took ~6 seconds with visible project switching, multiple sleep/poll cycles,
and fragile state management.

## Solution: `pasteAnchored:` Swizzle

SpliceKit swizzles `-[FFAnchoredTimelineModule pasteAnchored:]` to transparently
convert FCPXML to native clipboard format before the original paste runs.

### How It Works

```
User calls paste_fcpxml() or timeline_action("pasteAsConnected") / ("paste")
  → pasteAnchored: or paste: fires
    → SpliceKit_handleFCPXMLPaste() checks hasEdits: on pasteboard
      → YES: call original (normal native paste)
      → NO: call SpliceKit_convertFCPXMLToNativeClipboard()
        → Check containsXML? NO → return, call original
        → Check cache (FNV-1a hash of XML + library UUID)
          → HIT: write cached native data to pasteboard, return YES
          → MISS: continue with import pipeline
        → Inject unique project name (_SKPaste_XXXXX)
        → Import via FFXMLTranslationTask from a private pasteboard
        → Find the new project in _deepLoadedSequences (by name)
        → copyWithSelection:selectedRange:toPasteboard: → native data on pasteboard
        → Cache the native data for future pastes
        → Move the temp project to the library's trash
      → Call original paste (now finds native data)
```

The conversion and the paste share one undo group, so one Undo reverses both.

### Key Design Decisions

**Both paste modes swizzled**

`pasteAnchored:` (paste as connected) and `paste:` (insert paste) are both
swizzled through a shared handler `SpliceKit_handleFCPXMLPaste()`. Both go
through the same `_addItemsWithPasteboard:` internal path with different
`pasteMode` values.

**The temporary project is never opened**

`copyWithSelection:selectedRange:toPasteboard:` works on a project that is not in
the timeline, so there is no project switch, screen flicker or playhead change.
`_deepLoadedSequences` returns two objects with the project's name: the project
and an empty reference clip to it. `SpliceKit_projectSequence()` resolves either
one to the project. Copying from the reference clip gives an empty result.

**No progress sheet**

`importClipsWithOptions:taskDelegate:` with a nil delegate skips the animated
progress sheet, which takes longer than the import. If that import is refused, the
conversion retries through the normal path, where FCP can ask its questions.

**Caching**

Native clipboard data is cached in an `NSCache` keyed by `libraryUUID_hash`.
The FNV-1a hash of the FCPXML string provides fast, collision-resistant
lookup. Cache has a 50MB cost limit (~3,000 typical clips). Repeat pastes
of the same FCPXML skip the entire import pipeline.

**Swizzle point: `pasteAnchored:`/`paste:` not `editsFromPasteboard:`**

`editsFromPasteboard:` is called while holding FFModelLock's write lock.
The paste methods run before the lock is taken, so they can import.

**Unique project name injection**

The FCPXML's `<project name="...">` is replaced with `_SKPaste_XXXXX` via
regex before import. This ensures we find our exact temp project in
`_deepLoadedSequences`, even when the library contains dozens of old
temp projects from previous caption runs.

Captions do not use this path. They are created in place through
`Sources/SpliceKitTimelineEdit.h`.

## FCP Internal Architecture (from decompilation)

### The Paste Call Chain

```
pasteAnchored:
  v7 = NSPasteboardNameGeneral
  skimmingTime → atTime
  _addItemsWithPasteboard:atTime:pasteMode:backtimed:useSelectedRange:
    trackType:container:changesUnderActionHandler:
      FFPasteboard.initWithName: (wraps general pasteboard)
      FFModelLock._writeLock
      FFAnchoredSequence.editsFromPasteboard:trackType:videoProps:
        displayDropFrame:isLoneTransition:userInfoMap:
          FFPasteboard.hasEdits: → checks for native data categories
          FFPasteboard.newEditsWithProject:mediaByReferenceOnly:options:
            → _newObjectsWithProject:assetFlags:fromURL:options:userInfoMap:
              → _newObjectsWithProjectCore: (THE CORE)
      FFPasteboard.newMarkersWithProject:options:
      FFModelLock._writeUnlock
      FFAnchoredSequence.actionAddItemsOnPasteboard:editsToAdd:videoProps:
        displayDropFrame:atTime:pasteMode:backtimed:rangeOfMedia:rootItem:
        needsMediaReferencesChecking:needsConsolidatedEffectsChecking:error:
```

### FCP's Built-in FCPXML Paste Path (Blocked)

`_newObjectsWithProjectCore:` at address `0x4B5640` in Flexo actually HAS
complete FCPXML import handling:

```c
// At LABEL_59: No FFPasteboardItem found
if ([pasteboard containsXML]) {
    task = [FFXMLTranslationTask translationTaskForPasteboard:pb];
    if (task && !task.error && task.contentType == 2) {
        // Set up import options, import, get clips
        [task importClipsWithOptions:options taskDelegate:delegate];
        imported = [task clipsAndRangesImportedInEvent:targetEvent];
        for (item in imported) {
            if (!item.object.isProject) result.add(item);
        }
    }
}
```

**Three gates prevent this from working:**

| Gate | Where | What blocks |
|------|-------|-------------|
| `hasEdits:` | `editsFromPasteboard:` | Returns NO for FCPXML → `newEditsWithProject:` never called |
| `contentType == 2` | `_newObjectsWithProjectCore:` | Only `<project>`-rooted FCPXML passes (not `<library>` wrapped) |
| `!isProject` filter | `_newObjectsWithProjectCore:` | Imported project objects are excluded → 0 clips returned |

No FCPXML structure satisfies all three simultaneously:
- `<library>` wrapped → contentType=0 (fails gate 2)
- `<event>` wrapped → contentType=1 (fails gate 2)
- `<project>` only → contentType=2 (passes gate 2, but all imports are project objects → fails gate 3)
- Spine-only → contentType varies, rejected by `importClipsWithOptions:` entirely

### Native Clipboard Format

When FCP copies clips, the pasteboard contains exactly one type:
`com.apple.flexo.proFFPasteboardUTI`

The data is an `NSKeyedArchiver` binary plist (~15KB) with three top-level keys:

| Key | Content |
|-----|---------|
| `ffpasteboardobject` | NSKeyedArchiver data (FFAnchoredMediaComponent, FFAsset, FFEffectStack, etc.) |
| `ffpasteboardcopiedtypes` | Metadata dict (e.g. `{"pb_anchoredObject": {"count": 1}}`) |
| `kffmodelobjectIDs` | Empty array |

The library document ID is embedded inside the NSKeyedArchiver data, not at top level.

### Key Methods

| Method | Class | Purpose |
|--------|-------|---------|
| `hasEdits:` | FFPasteboard | Checks for native edit/anchoredObject categories |
| `newEditsWithProject:mediaByReferenceOnly:options:userInfoMap:` | FFPasteboard | Deserializes native data → clip objects |
| `writeAnchoredObjects:options:` | FFPasteboard | Serializes clip objects → native pasteboard format |
| `containsXML` | NSPasteboard (Interchange) | Checks for FCPXML on pasteboard |
| `initForPasteboard:` | FFXMLTranslationTask | Parses FCPXML from pasteboard |
| `importClipsWithOptions:` | FFXMLTranslationTask | Imports parsed FCPXML into library |
| `importedEvents` | FFXMLTranslationTask | Returns FFMediaEventProject array of imported events |
| `allImportedClipsAndRanges` | FFXMLTranslationTask | Returns FigTimeRangeAndObject set (often empty) |
| `editsFromPasteboard:trackType:videoProps:displayDropFrame:isLoneTransition:userInfoMap:` | FFAnchoredSequence | Main paste pipeline entry point |
| `loadEditorForSequence:` | PEEditorContainerModule | Switches active timeline |
| `_deepLoadedSequences` | FFLibrary | Returns all loaded sequences in library |

### FCPXML Pasteboard Types

| Type | UTI String | Required? |
|------|-----------|-----------|
| Generic | `com.apple.finalcutpro.xml` | YES — must be present for paste |
| v1-12 | `com.apple.finalcutpro.xml.v1-12` | Optional |
| v1-13 | `com.apple.finalcutpro.xml.v1-13` | Optional |
| v1-14 | `com.apple.finalcutpro.xml.v1-14` | Optional (FCP 11.1+) |

Note: v1-11 and earlier are NOT in FCP's readable types. Generic alone is sufficient.
Version-specific UTI alone (without generic) does NOT enable paste.

### FCPXML contentType Values

| Value | Root element | Result |
|-------|-------------|--------|
| 0 | `<library>` | Rejected by contentType check |
| 1 | `<event>` | Rejected by contentType check |
| 2 | `<project>` | Passes check but imports as project (filtered out) |

## Files

| File | What |
|------|------|
| `Sources/Server/SpliceKitFCPXMLDirectPaste.m` | Swizzle implementation (`SpliceKit_swizzled_pasteAnchored`) |
| `Sources/SpliceKit.h` | Function declaration (`SpliceKit_installFCPXMLPasteSwizzle`) |
| `Sources/Core/SpliceKit.m` | Install call in `SpliceKit_appDidLaunch()` |

## Tested Approaches (What Didn't Work)

| # | Approach | Result |
|---|----------|--------|
| 1 | Spine-only FCPXML → `importClipsWithOptions:` | Rejected — needs `<library>` wrapper |
| 2 | FCPXML on pasteboard → `pasteAnchored:` directly | Silently ignored — needs native format |
| 3 | Full FCPXML matching existing project name | Creates separate project, no merge |
| 4 | FCPXML → `anchorWithPasteboard:` | No effect (expects effect IDs, not XML) or crash |
| 5 | `FFXMLTranslationTask.exportToPasteboard:` → paste | Exports XML format, not native |
| 6 | Direct model copy (`addAnchoredItemsObject:`) | Objects can't be moved between sequences |
| 7 | `timelineView:addItems:toPasteboardWithName:` | Items from unloaded sequences are empty stubs |
| 8 | `writeAnchoredObjects:options:` with spine items | Writes native data but spine gaps don't paste as connected |
| 9 | Swizzle `hasEdits:` to unlock built-in FCPXML path | contentType + isProject gates still block |

## Related Documentation

- `docs/FCP_PASTEBOARD_MEDIA_LINKING.md` — Pasteboard format testing results
- `docs/CAPTION_SYSTEM_INTERNALS.md` — Caption system architecture
- `docs/FCPXML_FORMAT_REFERENCE.md` — FCPXML specification
