//
//  SpliceKitCaptionPanelWordProgressBasicTitles.m
//  Renders Basic Title FCPXML with one title per segment or one highlighted title per word.
//

#import "SpliceKitCaptionPanelInternal.h"

@implementation SpliceKitCaptionXML (BasicTitles)

- (NSString *)segmentTitleXMLForSegment:(SpliceKitCaptionSegment *)seg styleIndex:(NSUInteger)index {
    SpliceKitCaptionStyle *style = self.style;
    NSString *text = style.allCaps ? seg.text.uppercaseString : seg.text;
    NSString *offset = SpliceKitCaption_durRational(seg.startTime, self.fdNum, self.fdDen);
    NSString *duration = SpliceKitCaption_durRational(MAX(seg.duration, 0.1), self.fdNum, self.fdDen);
    NSString *fontName = style.font ?: @"Helvetica";
    NSString *family = [NSFont fontWithName:fontName size:style.fontSize].familyName ?: fontName;
    if ([family containsString:@"-"]) family = [family componentsSeparatedByString:@"-"].firstObject;

    double y = 0;
    switch (style.position) {
        case SpliceKitCaptionPositionBottom: y = -(self.videoHeight * 0.7); break;
        case SpliceKitCaptionPositionTop: y = self.videoHeight * 0.7; break;
        case SpliceKitCaptionPositionCenter: break;
        case SpliceKitCaptionPositionCustom: y = style.customYOffset * 2.0; break;
    }

    NSMutableString *xml = [NSMutableString stringWithFormat:
        @"        <title ref=\"r2\" offset=\"%@\" name=\"Cap%03lu\" duration=\"%@\" start=\"3600s\">\n",
        offset, (unsigned long)seg.segmentIndex + 1, duration];
    if (fabs(y) >= 1.0) {
        [xml appendFormat:@"            <param name=\"Content Position\" key=\"9999/10003/1/100/101\" value=\"0 %.0f\"/>\n", y];
    }
    [xml appendFormat:
        @"            <text><text-style ref=\"ts%lu\">%@</text-style></text>\n"
        @"            <text-style-def id=\"ts%lu\"><text-style font=\"%@\" fontSize=\"%.0f\" fontColor=\"%@\" alignment=\"center\"/></text-style-def>\n"
        @"        </title>\n",
        (unsigned long)index, SpliceKitCaption_escapeXML(text), (unsigned long)index,
        SpliceKitCaption_escapeXML(family), style.fontSize, SpliceKitCaption_colorToFCPXML(style.textColor)];
    return xml;
}

@end
