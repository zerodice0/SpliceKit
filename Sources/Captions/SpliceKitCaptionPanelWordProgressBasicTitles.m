//
//  SpliceKitCaptionPanelWordProgressBasicTitles.m
//  Renders Basic Title FCPXML with one title per segment or one highlighted title per word.
//

#import "SpliceKitCaptionPanelInternal.h"

@implementation SpliceKitCaptionPanel (WordProgressBasicTitles)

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

@end
