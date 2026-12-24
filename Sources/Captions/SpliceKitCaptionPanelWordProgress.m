//
//  SpliceKitCaptionPanelWordProgress.m
//  Builds styled FCPXML title elements with positioning and optional keyframes.
//  In word-highlight mode, each word gets a sequential title that highlights
//  it while dimming the rest of the segment.
//

#import "SpliceKitCaptionPanelInternal.h"

#pragma mark - Word-Progress Template Config (SpliceKit Caption)
//
// The legacy word-progress title export emits only 3 params per title:
// Content Position, Content Opacity (fade-out), and Custom Speed
// (word-progress keyframes). All other params (Animate=Word, Speed=Custom,
// highlight colors, glow, etc.) are baked into the Motion template defaults.
//
// Content Position and Content Opacity key paths are universal (on the Widget's
// Content layer 10003). Custom Speed path depends on the template hierarchy:
//   Content (10003) → Text (10061) → behaviors (4) → SeqText (500001) → Controls (201) → CustomSpeed (209)
//
static NSString * const kWP_ContentPositionKey = @"9999/10003/1/100/101";
static NSString * const kWP_ContentOpacityKey  = @"9999/10003/1/200/202";

// Sequence Text behavior key path captured from the legacy template hierarchy.
// Content(10003) → TextGroup01-03 → Text(10061) → SeqText(3291121706)
static NSString * const kWP_CustomSpeedKey     = @"9999/10003/3336225139/3336225138/3336087544/10061/4/3291121706/201/209";

// Content opacity fade-out: 5 frames before clip end
static const double kWP_FadeOutDuration = 5.0 / 30.0;

@implementation SpliceKitCaptionPanel (WordProgress)

#pragma mark - Word-Progress Caption Generation

// Compute Custom Speed keyframe XML for a segment's words.
// Progress = (i+1)/N, capped at 0.999. Hold keyframes during inter-word gaps.
- (NSString *)wordProgressKeyframesForSegment:(SpliceKitCaptionSegment *)seg {
    NSUInteger N = seg.words.count;
    if (N == 0) return @"";
    int fdN = self.fdNum, fdD = self.fdDen;
    NSMutableString *kf = [NSMutableString string];
    [kf appendString:@"<keyframeAnimation>\n"];

    // Initial keyframe at segment start
    [kf appendFormat:@"                                            "
        @"<keyframe time=\"%@\" value=\"0\" curve=\"linear\"/>\n",
        SpliceKitCaption_durRational(seg.startTime, fdN, fdD)];

    for (NSUInteger i = 0; i < N; i++) {
        SpliceKitTranscriptWord *w = seg.words[i];
        double progress = (i == N - 1) ? 0.999
            : MIN(floor((double)(i + 1) / (double)N * 1000.0) / 1000.0, 0.999);

        // Jump to this word's progress at word start
        [kf appendFormat:@"                                            "
            @"<keyframe time=\"%@\" value=\"%.3f\" curve=\"linear\"/>\n",
            SpliceKitCaption_durRational(w.startTime, fdN, fdD), progress];

        // Hold during silence gap before next word
        if (i < N - 1 && seg.words[i + 1].startTime - w.endTime > 0.01) {
            [kf appendFormat:@"                                            "
                @"<keyframe time=\"%@\" value=\"%.3f\" curve=\"linear\"/>\n",
                SpliceKitCaption_durRational(w.endTime, fdN, fdD), progress];
        }
    }
    [kf appendString:@"                                        </keyframeAnimation>"];
    return kf;
}

// Build a base64 JSON blob with per-word timing data for the legacy re-edit payload.
- (NSString *)wordProgressBase64ForSegment:(SpliceKitCaptionSegment *)seg {
    SpliceKitCaptionStyle *s = self.style;
    NSUInteger N = seg.words.count;
    if (N == 0) return @"";
    int fdN = self.fdNum, fdD = self.fdDen;

    NSMutableArray *wordDicts = [NSMutableArray arrayWithCapacity:N];
    for (NSUInteger i = 0; i < N; i++) {
        SpliceKitTranscriptWord *w = seg.words[i];
        double pct = (i == N - 1) ? 0.999
            : MIN(floor((double)(i + 1) / (double)N * 1000.0) / 1000.0, 0.999);
        [wordDicts addObject:@{
            @"Text": w.text ?: @"",
            @"StartTime": SpliceKitCaption_durRational(w.startTime, fdN, fdD),
            @"EndTime": SpliceKitCaption_durRational(w.endTime, fdN, fdD),
            @"RawStartTime": [NSString stringWithFormat:@"%d/100s", (int)round(w.startTime * 100)],
            @"RawEndTime": [NSString stringWithFormat:@"%d/100s", (int)round(w.endTime * 100)],
            @"Percent": [NSString stringWithFormat:@"%.6f", pct],
            @"Data": @{@"DashedWord": @"0", @"LastWordInSentence": @"0"},
        }];
    }

    NSString *fontName = s.font ?: @"Helvetica";
    NSFont *f = [NSFont fontWithName:fontName size:s.fontSize];
    NSString *family = f ? f.familyName : fontName;
    if ([family containsString:@"-"]) family = [family componentsSeparatedByString:@"-"].firstObject;

    NSDictionary *blob = @{
        @"Version": @1, @"Type": @"1", @"Language": @"english",
        @"StartTime": SpliceKitCaption_durRational(seg.startTime, fdN, fdD),
        @"Words": wordDicts,
        @"Style": @{
            @"TextSize": @((int)s.fontSize), @"FontFamily": family,
            @"FontName": fontName, @"FontFace": s.fontFace ?: @"Regular",
            @"FillColor": SpliceKitCaption_colorToFCPXML(s.textColor),
            @"StrokeColor": s.outlineColor ? SpliceKitCaption_colorToFCPXML(s.outlineColor) : @"",
            @"WordByWord": @YES, @"TemplateName": @"Basic Title",
            @"PositionY": @(-35), @"LineCount": @1, @"TextWidth": @0.6,
            @"Uppercase": @(s.allCaps), @"Lowercase": @NO,
            @"AnimationIn": @YES, @"AnimationOut": @YES, @"HidePunctuation": @NO,
        },
        @"Id": [NSString stringWithFormat:@"%.0f.%u",
                [[NSDate date] timeIntervalSince1970] * 1000, arc4random() % 1000],
    };

    NSData *json = [NSJSONSerialization dataWithJSONObject:blob
                                                  options:NSJSONWritingSortedKeys | NSJSONWritingPrettyPrinted
                                                    error:nil];
    return json ? [json base64EncodedStringWithOptions:0] : @"";
}

// Generate one <title> XML element with word-progress params.
// Only emits the 3 params used by the legacy word-progress title format
// (Position, Opacity, Custom Speed).
// All other behavior params (Animate=Word, highlight colors, etc.) are template defaults.
- (NSString *)wordProgressTitleXMLForSegment:(SpliceKitCaptionSegment *)seg
                                   tsCounter:(int *)tsCounter
                                      indent:(NSString *)indent
                                        lane:(NSString *)lane {
    SpliceKitCaptionStyle *s = self.style;
    int fdN = self.fdNum, fdD = self.fdDen;
    double segDur = MAX(seg.duration, 0.1);
    NSString *text = s.allCaps ? [seg.text uppercaseString] : seg.text;
    NSString *offsetStr = SpliceKitCaption_durRational(seg.startTime, fdN, fdD);
    NSString *durStr = SpliceKitCaption_durRational(segDur, fdN, fdD);

    // Position Y from the legacy moti height mapping (motiHeight * posY / 100)
    CGFloat posY = -756;  // default lower-third position matching the legacy template
    if (self.style.position == SpliceKitCaptionPositionCenter) posY = 0;
    else if (self.style.position == SpliceKitCaptionPositionTop) posY = 756;
    else if (self.style.position == SpliceKitCaptionPositionCustom) posY = self.style.customYOffset;

    // Resolve font
    NSString *fontName = s.font ?: @"Helvetica";
    NSFont *resolvedFont = [NSFont fontWithName:fontName size:s.fontSize];
    NSString *familyName = resolvedFont ? resolvedFont.familyName : fontName;
    if ([familyName containsString:@"-"]) familyName = [familyName componentsSeparatedByString:@"-"].firstObject;
    NSString *fontFace = s.fontFace ?: @"Regular";
    NSString *fontColorStr = SpliceKitCaption_colorToFCPXML(s.textColor);

    // Highlight color for strokeColor (template uses it for the glow effect)
    NSColor *hilite = s.highlightColor ?: [NSColor yellowColor];
    NSString *hiliteStr = SpliceKitCaption_colorToFCPXML(hilite);

    // Text style IDs
    int base = (*tsCounter);
    NSString *tsVis = [NSString stringWithFormat:@"ts%d", base];
    NSString *tsPunct = [NSString stringWithFormat:@"ts%d", base + 1];
    NSString *tsHidden = [NSString stringWithFormat:@"ts%d", base + 2];
    *tsCounter = base + 3;

    // Split trailing punctuation
    NSString *mainText = text, *punctText = @"";
    if (text.length > 1) {
        unichar last = [text characterAtIndex:text.length - 1];
        if (last == '.' || last == ',' || last == '!' || last == '?' || last == ';' || last == ':') {
            mainText = [text substringToIndex:text.length - 1];
            punctText = [text substringFromIndex:text.length - 1];
        }
    }

    // Keyframes and blob
    NSString *kfXML = [self wordProgressKeyframesForSegment:seg];
    NSString *b64 = [self wordProgressBase64ForSegment:seg];

    // Fade-out times
    double fadeStart = MAX(seg.endTime - kWP_FadeOutDuration, seg.startTime);
    NSString *fadeStartStr = SpliceKitCaption_durRational(fadeStart, fdN, fdD);
    NSString *fadeEndStr = SpliceKitCaption_durRational(seg.endTime, fdN, fdD);

    NSMutableString *xml = [NSMutableString string];
    NSString *laneAttr = lane ? [NSString stringWithFormat:@" lane=\"%@\"", lane] : @"";

    // <title> — use start="3600s" (FCP standard for Motion titles)
    [xml appendFormat:@"%@<title ref=\"r2\"%@ offset=\"%@\" name=\"%@\" duration=\"%@\" start=\"3600s\">\n",
        indent, laneAttr, offsetStr, SpliceKitCaption_escapeXML(text), durStr];

    // Param 1: Content Position (in Motion template coordinate space)
    [xml appendFormat:@"%@    <param name=\"Content Position\" key=\"%@\" value=\"0 %.0f\"/>\n",
        indent, kWP_ContentPositionKey, posY];

    // Param 2: Content Opacity (fade-out at end)
    [xml appendFormat:@"%@    <param name=\"Content Opacity\" key=\"%@\">\n", indent, kWP_ContentOpacityKey];
    [xml appendFormat:@"%@        <keyframeAnimation>\n", indent];
    [xml appendFormat:@"%@            <keyframe time=\"%@\" value=\"1\" curve=\"linear\"/>\n", indent, fadeStartStr];
    [xml appendFormat:@"%@            <keyframe time=\"%@\" value=\"0\" curve=\"linear\"/>\n", indent, fadeEndStr];
    [xml appendFormat:@"%@        </keyframeAnimation>\n", indent];
    [xml appendFormat:@"%@    </param>\n", indent];

    // Param 3: Custom Speed (word-progress keyframes)
    [xml appendFormat:@"%@    <param name=\"Custom Speed\" key=\"%@\">\n", indent, kWP_CustomSpeedKey];
    [xml appendFormat:@"%@        %@\n", indent, kfXML];
    [xml appendFormat:@"%@    </param>\n", indent];

    // Visible text
    [xml appendFormat:@"%@    <text>\n", indent];
    [xml appendFormat:@"%@        <text-style ref=\"%@\">%@</text-style>\n",
        indent, tsVis, SpliceKitCaption_escapeXML(mainText)];
    if (punctText.length > 0) {
        [xml appendFormat:@"%@        <text-style ref=\"%@\">%@</text-style>\n",
            indent, tsPunct, SpliceKitCaption_escapeXML(punctText)];
    }
    [xml appendFormat:@"%@    </text>\n", indent];

    // Hidden text (base64 JSON blob for re-editing)
    if (b64.length > 0) {
        [xml appendFormat:@"%@    <text>\n", indent];
        [xml appendFormat:@"%@        <text-style ref=\"%@\">%@</text-style>\n", indent, tsHidden, b64];
        [xml appendFormat:@"%@    </text>\n", indent];
    }

    // Text style definitions
    [xml appendFormat:@"%@    <text-style-def id=\"%@\">\n", indent, tsVis];
    [xml appendFormat:@"%@        <text-style font=\"%@\" fontSize=\"%.0f\" fontFace=\"%@\" "
        @"fontColor=\"%@\" strokeColor=\"%@\" strokeWidth=\"0\" "
        @"shadowColor=\"0 0 0 0.1947\" kerning=\"-3.2\" alignment=\"center\">\n",
        indent, SpliceKitCaption_escapeXML(familyName), s.fontSize, fontFace, fontColorStr, hiliteStr];
    [xml appendFormat:@"%@            <param name=\"MotionSimpleValues\" key=\"MotionTextStyle:SimpleValues\">\n", indent];
    [xml appendFormat:@"%@                <param name=\"motionTextTracking\" key=\"tracking\" value=\"-3.2\"/>\n", indent];
    [xml appendFormat:@"%@            </param>\n", indent];
    [xml appendFormat:@"%@        </text-style>\n", indent];
    [xml appendFormat:@"%@    </text-style-def>\n", indent];
    if (punctText.length > 0) {
        [xml appendFormat:@"%@    <text-style-def id=\"%@\">\n", indent, tsPunct];
        [xml appendFormat:@"%@        <text-style font=\"%@\" fontSize=\"%.0f\" fontFace=\"%@\" "
            @"fontColor=\"%@\" strokeColor=\"%@\" strokeWidth=\"0\" "
            @"shadowColor=\"0 0 0 0.1947\" alignment=\"center\"/>\n",
            indent, SpliceKitCaption_escapeXML(familyName), s.fontSize, fontFace, fontColorStr, hiliteStr];
        [xml appendFormat:@"%@    </text-style-def>\n", indent];
    }
    if (b64.length > 0) {
        [xml appendFormat:@"%@    <text-style-def id=\"%@\">\n", indent, tsHidden];
        [xml appendFormat:@"%@        <text-style font=\"Saira\" fontSize=\"6\" fontFace=\"Regular\" "
            @"fontColor=\"0.946308 0.946308 1 1\" alignment=\"center\"/>\n", indent];
        [xml appendFormat:@"%@    </text-style-def>\n", indent];
    }

    [xml appendFormat:@"%@</title>\n", indent];
    return xml;
}

// Generate a single segment-level title with an explicit offset in the spine.
// This avoids spacer gaps and produces the same kind of compact connected
// storyline structure that FCP serializes for dragged/pasted title storylines.
- (NSString *)segmentTitleXMLForSegment:(SpliceKitCaptionSegment *)seg
                              tsCounter:(int *)tsCounter
                                 indent:(NSString *)indent
                                   lane:(NSString *)lane {
    SpliceKitCaptionStyle *s = self.style;
    int fdN = self.fdNum, fdD = self.fdDen;
    double segDur = MAX(seg.duration, 0.1);
    NSString *text = s.allCaps ? [seg.text uppercaseString] : seg.text;
    NSString *offsetStr = SpliceKitCaption_durRational(seg.startTime, fdN, fdD);
    NSString *durStr = SpliceKitCaption_durRational(segDur, fdN, fdD);
    NSString *tsID = [NSString stringWithFormat:@"ts%d", (*tsCounter)++];
    NSString *tsDef = [self textStyleXMLWithID:tsID color:s.textColor isHighlight:NO];
    NSString *laneAttr = lane ? [NSString stringWithFormat:@" lane=\"%@\"", lane] : @"";

    NSMutableString *xml = [NSMutableString string];
    [xml appendFormat:@"%@<title ref=\"r2\"%@ offset=\"%@\" name=\"Cap%03lu\" duration=\"%@\" start=\"3600s\">\n",
        indent, laneAttr, offsetStr, (unsigned long)seg.segmentIndex + 1, durStr];
    NSString *posParam = [self contentPositionParamXML];
    if (posParam.length > 0) [xml appendFormat:@"%@    %@", indent, posParam];
    [xml appendFormat:@"%@    <text><text-style ref=\"%@\">%@</text-style></text>\n",
        indent, tsID, SpliceKitCaption_escapeXML(text)];
    [xml appendFormat:@"%@    %@\n", indent, tsDef];
    [xml appendFormat:@"%@</title>\n", indent];
    return xml;
}

// Generate per-word highlight titles for a segment using Basic Title.
// One <title> per word timing — all words visible, active word highlighted.
- (NSString *)wordHighlightTitlesForSegment:(SpliceKitCaptionSegment *)seg
                                  tsCounter:(int *)tsCounter
                                     indent:(NSString *)indent
                                       lane:(NSString *)lane {
    SpliceKitCaptionStyle *s = self.style;
    int fdN = self.fdNum, fdD = self.fdDen;
    NSArray<SpliceKitTranscriptWord *> *words = seg.words;
    if (words.count == 0) return @"";

    // Resolve font family (FCPXML needs family name, not PostScript name)
    NSString *fontName = s.font ?: @"Helvetica";
    NSFont *resolvedFont = [NSFont fontWithName:fontName size:s.fontSize];
    NSString *familyName = resolvedFont ? resolvedFont.familyName : fontName;
    if ([familyName containsString:@"-"])
        familyName = [familyName componentsSeparatedByString:@"-"].firstObject;

    // Basic Title's coordinate system renders text larger than the custom template.
    // Scale to ~2/3 for equivalent visual size at 1080p.
    CGFloat fontSize = round(s.fontSize * 0.67);

    NSColor *hilite = s.highlightColor ?: [NSColor yellowColor];
    NSString *highlightColorStr = SpliceKitCaption_colorToFCPXML(hilite);
    NSString *baseColorStr = SpliceKitCaption_colorToFCPXML(s.textColor);

    NSMutableString *xml = [NSMutableString string];
    NSString *laneAttr = lane ? [NSString stringWithFormat:@" lane=\"%@\"", lane] : @"";

    for (NSUInteger i = 0; i < words.count; i++) {
        SpliceKitTranscriptWord *word = words[i];

        // Title starts when this word starts, ends when next word starts (or segment ends)
        double titleStart = word.startTime;
        double titleEnd = (i + 1 < words.count) ? words[i + 1].startTime : seg.endTime;
        if (!isfinite(titleEnd) || titleEnd <= titleStart) {
            titleEnd = titleStart + ((double)MAX(fdN, 1) / (double)MAX(fdD, 1));
        }
        long long startFrames = SpliceKitCaption_frameCountForSeconds(titleStart, fdN, fdD, YES);
        long long endFrames = SpliceKitCaption_frameCountForSeconds(titleEnd, fdN, fdD, NO);
        if (endFrames <= startFrames) endFrames = startFrames + 1;
        long long durationFrames = MAX(endFrames - startFrames, 1);

        NSString *offsetStr = SpliceKitCaption_frameRational(startFrames, fdN, fdD);
        NSString *durStr = SpliceKitCaption_frameRational(durationFrames, fdN, fdD);

        int tsBase = (*tsCounter);
        NSString *tsH = [NSString stringWithFormat:@"ts%d", tsBase];
        NSString *tsB = [NSString stringWithFormat:@"ts%d", tsBase + 1];
        *tsCounter = tsBase + 2;

        [xml appendFormat:@"%@<title ref=\"r2\"%@ offset=\"%@\" name=\"Cap%03lu-%lu\" "
            @"duration=\"%@\" start=\"3600s\">\n",
            indent, laneAttr, offsetStr,
            (unsigned long)seg.segmentIndex + 1, (unsigned long)i + 1, durStr];

        // Position via Motion template param — must come BEFORE <text> in FCPXML.
        // Key 9999/10003/1/100/101 = Content Position on the Widget layer.
        [xml appendFormat:@"%@    <param name=\"Position\" key=\"9999/10003/1/100/101\" value=\"0 -447\"/>\n", indent];

        // Text with per-word highlighting: only the active word gets the
        // highlight color; all other words stay at the base color.
        [xml appendFormat:@"%@    <text>\n", indent];
        for (NSUInteger j = 0; j < words.count; j++) {
            NSString *w = s.allCaps ? [words[j].text uppercaseString] : words[j].text;
            NSString *ref = (j == i) ? tsH : tsB;
            NSString *space = (j > 0) ? @" " : @"";
            [xml appendFormat:@"%@        <text-style ref=\"%@\">%@%@</text-style>\n",
                indent, ref, space, SpliceKitCaption_escapeXML(w)];
        }
        [xml appendFormat:@"%@    </text>\n", indent];

        // Drop shadow: black, 70% opacity, blur 2.43, distance 5, angle 315°
        // Shadow offset from polar: 5*cos(315°)=3.54, 5*sin(315°)=-3.54
        NSString *shadowAttrs = @" shadowColor=\"0 0 0 0.7\" shadowOffset=\"3.54 -3.54\" shadowBlurRadius=\"2.43\"";

        // Highlight text-style
        [xml appendFormat:@"%@    <text-style-def id=\"%@\">\n", indent, tsH];
        [xml appendFormat:@"%@        <text-style font=\"%@\" fontSize=\"%.0f\" "
            @"fontColor=\"%@\" alignment=\"center\"%@/>\n",
            indent, SpliceKitCaption_escapeXML(familyName), fontSize, highlightColorStr, shadowAttrs];
        [xml appendFormat:@"%@    </text-style-def>\n", indent];

        // Base text-style
        [xml appendFormat:@"%@    <text-style-def id=\"%@\">\n", indent, tsB];
        [xml appendFormat:@"%@        <text-style font=\"%@\" fontSize=\"%.0f\" "
            @"fontColor=\"%@\" alignment=\"center\"%@/>\n",
            indent, SpliceKitCaption_escapeXML(familyName), fontSize, baseColorStr, shadowAttrs];
        [xml appendFormat:@"%@    </text-style-def>\n", indent];

        [xml appendFormat:@"%@</title>\n", indent];
    }

    return xml;
}

// Generate a single title for one word position in a segment (spine-only format, no lane).
- (NSString *)wordHighlightTitleForSegment:(SpliceKitCaptionSegment *)seg
                                 wordIndex:(NSUInteger)i
                                 tsCounter:(int *)tsCounter
                                    indent:(NSString *)indent
                                  duration:(double)titleDur {
    SpliceKitCaptionStyle *s = self.style;
    int fdN = self.fdNum, fdD = self.fdDen;
    NSArray<SpliceKitTranscriptWord *> *words = seg.words;
    if (i >= words.count) return @"";

    NSString *fontName = s.font ?: @"Helvetica";
    NSFont *resolvedFont = [NSFont fontWithName:fontName size:s.fontSize];
    NSString *familyName = resolvedFont ? resolvedFont.familyName : fontName;
    if ([familyName containsString:@"-"])
        familyName = [familyName componentsSeparatedByString:@"-"].firstObject;

    CGFloat fontSize = round(s.fontSize * 0.67);
    NSColor *hilite = s.highlightColor ?: [NSColor yellowColor];
    NSString *highlightColorStr = SpliceKitCaption_colorToFCPXML(hilite);
    NSString *baseColorStr = SpliceKitCaption_colorToFCPXML(s.textColor);
    NSString *durStr = SpliceKitCaption_durRational(titleDur, fdN, fdD);
    NSString *shadowAttrs = @" shadowColor=\"0 0 0 0.7\" shadowOffset=\"3.54 -3.54\" shadowBlurRadius=\"2.43\"";

    int tsBase = (*tsCounter);
    NSString *tsH = [NSString stringWithFormat:@"ts%d", tsBase];
    NSString *tsB = [NSString stringWithFormat:@"ts%d", tsBase + 1];
    *tsCounter = tsBase + 2;

    NSMutableString *xml = [NSMutableString string];

    [xml appendFormat:@"%@<title ref=\"r2\" name=\"Cap%03lu-%lu\" duration=\"%@\" start=\"3600s\">\n",
        indent, (unsigned long)seg.segmentIndex + 1, (unsigned long)i + 1, durStr];

    // Content Position param — baked into FCPXML so every title gets it
    NSString *posParam = [self contentPositionParamXML];
    if (posParam.length > 0) [xml appendFormat:@"%@    %@", indent, posParam];
    // NOTE: Do NOT add <adjust-transform> here — it crashes FCP's FCPXML parser
    // when combined with multiple <text-style ref> elements (word-highlight mode).
    // Content Position param handles positioning for word-highlight titles.

    // Text with per-word highlighting
    [xml appendFormat:@"%@    <text>\n", indent];
    for (NSUInteger j = 0; j < words.count; j++) {
        NSString *w = s.allCaps ? [words[j].text uppercaseString] : words[j].text;
        NSString *ref = (j == i) ? tsH : tsB;
        NSString *space = (j > 0) ? @" " : @"";
        [xml appendFormat:@"%@        <text-style ref=\"%@\">%@%@</text-style>\n",
            indent, ref, space, SpliceKitCaption_escapeXML(w)];
    }
    [xml appendFormat:@"%@    </text>\n", indent];

    // Text style defs with drop shadow
    [xml appendFormat:@"%@    <text-style-def id=\"%@\">\n", indent, tsH];
    [xml appendFormat:@"%@        <text-style font=\"%@\" fontSize=\"%.0f\" "
        @"fontColor=\"%@\" alignment=\"center\"%@/>\n",
        indent, SpliceKitCaption_escapeXML(familyName), fontSize, highlightColorStr, shadowAttrs];
    [xml appendFormat:@"%@    </text-style-def>\n", indent];
    [xml appendFormat:@"%@    <text-style-def id=\"%@\">\n", indent, tsB];
    [xml appendFormat:@"%@        <text-style font=\"%@\" fontSize=\"%.0f\" "
        @"fontColor=\"%@\" alignment=\"center\"%@/>\n",
        indent, SpliceKitCaption_escapeXML(familyName), fontSize, baseColorStr, shadowAttrs];
    [xml appendFormat:@"%@    </text-style-def>\n", indent];

    [xml appendFormat:@"%@</title>\n", indent];
    return xml;
}

#pragma mark - FCPXML Builder Helpers

// Build the FCPXML document skeleton (resources + opening tags).
// Returns the gap anchor's duration string for use in closing tags.
- (NSMutableString *)buildFCPXMLHeader:(NSString *)projectName
                          totalDuration:(double)totalDuration
                              titleCount:(int *)outTitleCount
                              tsCounter:(int *)outTsCounter {
    int fdN = self.fdNum, fdD = self.fdDen;
    NSString *fmtId = @"r1";
    NSString *totalDurStr = SpliceKitCaption_durRational(totalDuration, fdN, fdD);
    NSString *titleEffectId = @"r2";

    NSMutableString *xml = [NSMutableString string];
    [xml appendString:@"<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"];
    [xml appendString:@"<!DOCTYPE fcpxml>\n\n"];
    [xml appendString:@"<fcpxml version=\"1.11\">\n"];
    // Drag-compatible FCPXML: <spine> at root level, no library/event/project wrapper.
    // This format is accepted by FCP's proFFPasteboardUTI drag handler and
    // anchorWithPasteboard:, inserting directly as a connected storyline.
    [xml appendString:@"    <resources>\n"];
    [xml appendFormat:@"        <format id=\"%@\" name=\"FFVideoFormat%dx%dp%d\" "
        @"frameDuration=\"%d/%ds\" width=\"%d\" height=\"%d\"/>\n",
        fmtId, self.videoWidth, self.videoHeight, (int)round(self.frameRate),
        fdN, fdD, self.videoWidth, self.videoHeight];
    // Use FCP's built-in Basic Title — available on all installations.
    [xml appendString:@"        <effect id=\"r2\" name=\"Basic Title\" "
        @"uid=\".../Titles.localized/Bumper:Opener.localized/Basic Title.localized/Basic Title.moti\"/>\n"];
    [xml appendString:@"    </resources>\n"];
    [xml appendString:@"    <spine>\n"];

    *outTitleCount = 0;
    *outTsCounter = 1;
    return xml;
}

- (void)appendFCPXMLFooter:(NSMutableString *)xml {
    // Close spine + fcpxml (drag format — no library/event/project wrapper)
    [xml appendString:@"    </spine>\n"];
    [xml appendString:@"</fcpxml>\n"];
}

// Build word-level FCPXML using the legacy word-progress approach:
// one title per segment with Custom Speed keyframes for word-by-word animation.
// Saved to /tmp for manual import / debugging.
- (NSString *)buildWordLevelFCPXML {
    double totalDuration = 0;
    for (SpliceKitCaptionSegment *seg in self.mutableSegments) {
        if (seg.endTime > totalDuration) totalDuration = seg.endTime;
    }
    totalDuration += 1.0;

    int fdN = self.fdNum, fdD = self.fdDen;
    NSString *totalDurStr = SpliceKitCaption_durRational(totalDuration, fdN, fdD);

    NSMutableString *xml = [NSMutableString string];
    [xml appendString:@"<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"];
    [xml appendString:@"<!DOCTYPE fcpxml>\n\n"];
    [xml appendString:@"<fcpxml version=\"1.14\">\n"];
    [xml appendString:@"    <resources>\n"];
    [xml appendFormat:@"        <format id=\"r1\" name=\"FFVideoFormat%dx%dp%d\" "
        @"frameDuration=\"%d/%ds\" width=\"%d\" height=\"%d\"/>\n",
        self.videoWidth, self.videoHeight, (int)round(self.frameRate),
        fdN, fdD, self.videoWidth, self.videoHeight];
    [xml appendString:@"        <effect id=\"r2\" name=\"Basic Title\" "
        @"uid=\".../Titles.localized/Bumper:Opener.localized/Basic Title.localized/Basic Title.moti\"/>\n"];
    [xml appendString:@"    </resources>\n"];
    [xml appendString:@"    <spine>\n"];

    int tsCounter = 1, titleCount = 0;
    for (SpliceKitCaptionSegment *seg in self.mutableSegments) {
        [xml appendString:[self wordProgressTitleXMLForSegment:seg
                                                    tsCounter:&tsCounter
                                                       indent:@"        "
                                                         lane:nil]];
        titleCount++;
    }

    [xml appendString:@"    </spine>\n"];
    [xml appendString:@"</fcpxml>\n"];

    SpliceKit_log(@"[Captions] Built word-progress FCPXML: %d titles, %lu bytes",
                  titleCount, (unsigned long)xml.length);
    return xml;
}

@end
