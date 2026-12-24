//
//  SpliceKitLiveCamPanelUIWidgets.m
//  Builds reusable LiveCam rows, sliders, labels, and section cards.
//

#import "SpliceKitLiveCamInternal.h"

@implementation SpliceKitLiveCamPanel (PanelUIWidgets)

- (NSTextField *)sectionTitleWithText:(NSString *)text {
    NSTextField *label = [NSTextField labelWithString:text ?: @""];
    label.font = [NSFont systemFontOfSize:12 weight:NSFontWeightSemibold];
    label.textColor = [NSColor secondaryLabelColor];
    return label;
}

- (NSView *)labeledRowWithLabel:(NSString *)label control:(NSView *)control {
    NSTextField *title = [NSTextField labelWithString:label ?: @""];
    title.font = [NSFont systemFontOfSize:11 weight:NSFontWeightMedium];
    title.textColor = [NSColor colorWithWhite:0.88 alpha:0.95];
    title.alignment = NSTextAlignmentCenter;
    title.translatesAutoresizingMaskIntoConstraints = NO;

    control.translatesAutoresizingMaskIntoConstraints = NO;

    NSStackView *row = [NSStackView stackViewWithViews:@[title, control]];
    row.translatesAutoresizingMaskIntoConstraints = NO;
    row.orientation = NSUserInterfaceLayoutOrientationVertical;
    row.spacing = 4.0;
    row.alignment = NSLayoutAttributeCenterX;
    row.distribution = NSStackViewDistributionGravityAreas;
    row.detachesHiddenViews = YES;
    return row;
}

- (NSView *)sliderRowWithLabel:(NSString *)label slider:(NSSlider *)slider {
    slider.translatesAutoresizingMaskIntoConstraints = NO;
    [slider.heightAnchor constraintEqualToConstant:20.0].active = YES;
    return [self labeledRowWithLabel:label control:slider];
}

- (NSView *)centeredViewRow:(NSView *)view {
    NSView *row = [[NSView alloc] initWithFrame:NSZeroRect];
    row.translatesAutoresizingMaskIntoConstraints = NO;
    view.translatesAutoresizingMaskIntoConstraints = NO;
    [row addSubview:view];
    [NSLayoutConstraint activateConstraints:@[
        [view.centerXAnchor constraintEqualToAnchor:row.centerXAnchor],
        [view.topAnchor constraintEqualToAnchor:row.topAnchor],
        [view.bottomAnchor constraintEqualToAnchor:row.bottomAnchor],
        [view.leadingAnchor constraintGreaterThanOrEqualToAnchor:row.leadingAnchor],
        [view.trailingAnchor constraintLessThanOrEqualToAnchor:row.trailingAnchor],
    ]];
    return row;
}

- (NSView *)pairedCenteredRowsWithFirstLabel:(NSString *)firstLabel
                                     firstControl:(NSView *)firstControl
                                        secondLabel:(NSString *)secondLabel
                                      secondControl:(NSView *)secondControl {
    NSView *firstRow = [self labeledRowWithLabel:firstLabel control:firstControl];
    NSView *secondRow = [self labeledRowWithLabel:secondLabel control:secondControl];
    NSStackView *row = [NSStackView stackViewWithViews:@[firstRow, secondRow]];
    row.translatesAutoresizingMaskIntoConstraints = NO;
    row.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    row.spacing = 12.0;
    row.distribution = NSStackViewDistributionFillEqually;
    row.alignment = NSLayoutAttributeCenterY;
    row.detachesHiddenViews = YES;
    return row;
}

- (NSSlider *)configuredSliderWithValue:(double)value
                               minValue:(double)minValue
                               maxValue:(double)maxValue {
    NSSlider *slider = [[NSSlider alloc] initWithFrame:NSZeroRect];
    slider.minValue = minValue;
    slider.maxValue = maxValue;
    slider.doubleValue = value;
    slider.target = self;
    slider.action = @selector(adjustmentSliderChanged:);
    return slider;
}

- (NSView *)sectionCardWithTitle:(NSString *)title
                            rows:(NSArray<NSView *> *)rows
                       titleColor:(NSColor *)titleColor {
    NSView *card = [[NSView alloc] initWithFrame:NSZeroRect];
    card.translatesAutoresizingMaskIntoConstraints = NO;
    card.wantsLayer = YES;
    card.layer.cornerRadius = 10.0;
    card.layer.borderWidth = 1.0;
    card.layer.borderColor = [[NSColor colorWithWhite:1.0 alpha:0.08] CGColor];
    card.layer.backgroundColor = [[NSColor colorWithCalibratedWhite:0.15 alpha:0.97] CGColor];

    // Uppercase small-caps title, kerned, muted color. Matches the FCP
    // Inspector / modern Apple pro-app style and drops the colored tints
    // the old design used for each section.
    NSTextField *titleLabel = [NSTextField labelWithString:@""];
    titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    titleLabel.alignment = NSTextAlignmentCenter;
    NSString *upper = [(title ?: @"") uppercaseString];
    NSMutableParagraphStyle *paragraph = [[NSMutableParagraphStyle alloc] init];
    paragraph.alignment = NSTextAlignmentCenter;
    NSMutableAttributedString *attr = [[NSMutableAttributedString alloc] initWithString:upper];
    [attr addAttributes:@{
        NSFontAttributeName: [NSFont systemFontOfSize:10 weight:NSFontWeightSemibold],
        NSForegroundColorAttributeName: [NSColor secondaryLabelColor],
        NSKernAttributeName: @(1.2),
        NSParagraphStyleAttributeName: paragraph,
    } range:NSMakeRange(0, attr.length)];
    titleLabel.attributedStringValue = attr;
    (void)titleColor; // intentionally ignored — consistent uppercase label color

    NSStackView *stack = [NSStackView stackViewWithViews:rows ?: @[]];
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    stack.orientation = NSUserInterfaceLayoutOrientationVertical;
    stack.spacing = 5.0;
    stack.alignment = NSLayoutAttributeCenterX;
    stack.detachesHiddenViews = YES;

    [card addSubview:titleLabel];
    [card addSubview:stack];

    // Stack's bottom uses `lessThanOrEqual` so when the card is forced to a
    // height larger than its natural content (e.g. the parent NSStackView
    // equalizes all 4 cards to the tallest one), the inner content stays
    // packed at the top and the extra space sits at the bottom of the card.
    // Without this, NSStackView's default gravity distribution spreads the
    // rows apart to fill the card, which is what made Camera sit at the
    // top and Resolution/Frame Rate/Quality drift to the bottom.
    [NSLayoutConstraint activateConstraints:@[
        [titleLabel.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:8.0],
        [titleLabel.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-8.0],
        [titleLabel.topAnchor constraintEqualToAnchor:card.topAnchor constant:8.0],

        [stack.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:8.0],
        [stack.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-8.0],
        [stack.topAnchor constraintEqualToAnchor:titleLabel.bottomAnchor constant:8.0],
        [stack.bottomAnchor constraintLessThanOrEqualToAnchor:card.bottomAnchor constant:-8.0],
    ]];

    return card;
}

- (NSTextField *)wrappingInfoLabelWithText:(NSString *)text {
    NSTextField *label = [NSTextField wrappingLabelWithString:text ?: @""];
    label.font = [NSFont systemFontOfSize:12];
    label.textColor = [NSColor colorWithWhite:0.77 alpha:0.95];
    label.maximumNumberOfLines = 3;
    label.translatesAutoresizingMaskIntoConstraints = NO;
    return label;
}

@end
