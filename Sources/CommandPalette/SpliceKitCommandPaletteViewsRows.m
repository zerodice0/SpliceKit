//
//  SpliceKitCommandPaletteViewsRows.m
//  Implements command table rows, selection, and the loading and separator cells.
//

#import "SpliceKitCommandPaletteInternal.h"

void FCPSelectSingleTableRow(NSTableView *tableView, NSInteger row) {
    if (!tableView || row < 0 || row >= tableView.numberOfRows) return;

    NSInteger rowCount = tableView.numberOfRows;
    NSIndexSet *previousSelection = tableView.selectedRowIndexes.copy;

    [tableView selectRowIndexes:[NSIndexSet indexSetWithIndex:row] byExtendingSelection:NO];
    [tableView scrollRowToVisible:row];

    NSMutableIndexSet *rowsToRedraw = [NSMutableIndexSet indexSetWithIndex:(NSUInteger)row];
    [previousSelection enumerateIndexesUsingBlock:^(NSUInteger idx, BOOL *stop) {
        if ((NSInteger)idx < rowCount) {
            [rowsToRedraw addIndex:idx];
        }
    }];

    NSIndexSet *columns = [NSIndexSet indexSetWithIndexesInRange:NSMakeRange(0, tableView.numberOfColumns)];
    if (rowsToRedraw.count > 0 && columns.count > 0) {
        [tableView reloadDataForRowIndexes:rowsToRedraw columnIndexes:columns];
    }
    [tableView setNeedsDisplay:YES];
    [tableView.enclosingScrollView.contentView setNeedsDisplay:YES];
}

@implementation SpliceKitPaletteRowView

- (BOOL)isOpaque {
    return NO;
}

- (void)drawSelectionInRect:(NSRect)dirtyRect {
    // Custom background handles both selected and unselected states.
}

- (void)drawBackgroundInRect:(NSRect)dirtyRect {
    // Row highlight/card rendering is handled by the reusable cell view. Drawing
    // it here can leave stale selected backgrounds when AppKit reuses row views.
}

- (void)drawSeparatorInRect:(NSRect)dirtyRect {
}

@end

@implementation SpliceKitCommandRowView

- (instancetype)initWithFrame:(NSRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.translatesAutoresizingMaskIntoConstraints = NO;
        self.wantsLayer = YES;

        _cardView = [[NSView alloc] initWithFrame:NSZeroRect];
        _cardView.wantsLayer = YES;
        _cardView.layer.cornerRadius = 18.0;
        _cardView.layer.masksToBounds = YES;
        _cardView.layer.borderWidth = 1.0;
        _cardView.translatesAutoresizingMaskIntoConstraints = NO;

        _iconPlate = [[NSView alloc] initWithFrame:NSZeroRect];
        _iconPlate.wantsLayer = YES;
        _iconPlate.layer.cornerRadius = 13.0;
        _iconPlate.layer.masksToBounds = YES;
        _iconPlate.translatesAutoresizingMaskIntoConstraints = NO;

        _iconView = [[NSImageView alloc] initWithFrame:NSZeroRect];
        _iconView.symbolConfiguration = [NSImageSymbolConfiguration configurationWithPointSize:16 weight:NSFontWeightSemibold];
        _iconView.translatesAutoresizingMaskIntoConstraints = NO;

        _starLabel = [NSTextField labelWithString:@""];
        _starLabel.font = [NSFont systemFontOfSize:11 weight:NSFontWeightSemibold];
        _starLabel.textColor = FCPPaletteColor(1.00, 0.82, 0.34, 0.95);
        _starLabel.translatesAutoresizingMaskIntoConstraints = NO;

        _nameLabel = [NSTextField labelWithString:@""];
        _nameLabel.font = [NSFont systemFontOfSize:14 weight:NSFontWeightSemibold];
        _nameLabel.textColor = FCPPaletteColor(1.0, 1.0, 1.0, 0.94);
        _nameLabel.translatesAutoresizingMaskIntoConstraints = NO;
        _nameLabel.lineBreakMode = NSLineBreakByTruncatingTail;

        _detailLabel = [NSTextField labelWithString:@""];
        _detailLabel.font = [NSFont systemFontOfSize:12 weight:NSFontWeightMedium];
        _detailLabel.textColor = FCPPaletteColor(0.86, 0.89, 0.96, 0.66);
        _detailLabel.translatesAutoresizingMaskIntoConstraints = NO;
        _detailLabel.lineBreakMode = NSLineBreakByTruncatingTail;

        _categoryLabel = [NSTextField labelWithString:@""];
        _categoryLabel.font = [NSFont systemFontOfSize:10 weight:NSFontWeightSemibold];
        _categoryLabel.textColor = FCPPaletteColor(0.92, 0.95, 1.0, 0.80);
        _categoryLabel.translatesAutoresizingMaskIntoConstraints = NO;
        _categoryLabel.alignment = NSTextAlignmentRight;

        _shortcutLabel = [NSTextField labelWithString:@""];
        _shortcutLabel.font = [NSFont monospacedSystemFontOfSize:10 weight:NSFontWeightMedium];
        _shortcutLabel.textColor = FCPPaletteColor(0.88, 0.92, 1.0, 0.54);
        _shortcutLabel.translatesAutoresizingMaskIntoConstraints = NO;
        _shortcutLabel.alignment = NSTextAlignmentRight;

        [self addSubview:_cardView positioned:NSWindowBelow relativeTo:nil];
        [self addSubview:_iconPlate];
        [_iconPlate addSubview:_iconView];
        [self addSubview:_starLabel];
        [self addSubview:_nameLabel];
        [self addSubview:_detailLabel];
        [self addSubview:_categoryLabel];
        [self addSubview:_shortcutLabel];

        [NSLayoutConstraint activateConstraints:@[
            [_cardView.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:12.0],
            [_cardView.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-12.0],
            [_cardView.topAnchor constraintEqualToAnchor:self.topAnchor constant:5.0],
            [_cardView.bottomAnchor constraintEqualToAnchor:self.bottomAnchor constant:-5.0],

            [_iconPlate.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:22.0],
            [_iconPlate.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
            [_iconPlate.widthAnchor constraintEqualToConstant:34.0],
            [_iconPlate.heightAnchor constraintEqualToConstant:34.0],

            [_iconView.centerXAnchor constraintEqualToAnchor:_iconPlate.centerXAnchor],
            [_iconView.centerYAnchor constraintEqualToAnchor:_iconPlate.centerYAnchor],
            [_iconView.widthAnchor constraintEqualToConstant:18.0],
            [_iconView.heightAnchor constraintEqualToConstant:18.0],

            [_starLabel.leadingAnchor constraintEqualToAnchor:_iconPlate.trailingAnchor constant:12.0],
            [_starLabel.topAnchor constraintEqualToAnchor:self.topAnchor constant:14.0],
            [_starLabel.widthAnchor constraintEqualToConstant:11.0],

            [_nameLabel.leadingAnchor constraintEqualToAnchor:_starLabel.trailingAnchor constant:6.0],
            [_nameLabel.topAnchor constraintEqualToAnchor:self.topAnchor constant:12.0],
            [_nameLabel.trailingAnchor constraintLessThanOrEqualToAnchor:_categoryLabel.leadingAnchor constant:-10.0],

            [_detailLabel.leadingAnchor constraintEqualToAnchor:_nameLabel.leadingAnchor],
            [_detailLabel.topAnchor constraintEqualToAnchor:_nameLabel.bottomAnchor constant:3.0],
            [_detailLabel.trailingAnchor constraintLessThanOrEqualToAnchor:_shortcutLabel.leadingAnchor constant:-10.0],

            [_categoryLabel.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-24.0],
            [_categoryLabel.topAnchor constraintEqualToAnchor:self.topAnchor constant:12.0],
            [_categoryLabel.widthAnchor constraintLessThanOrEqualToConstant:130.0],

            [_shortcutLabel.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-24.0],
            [_shortcutLabel.topAnchor constraintEqualToAnchor:_categoryLabel.bottomAnchor constant:6.0],
            [_shortcutLabel.widthAnchor constraintLessThanOrEqualToConstant:130.0],
        ]];
    }
    return self;
}

- (void)configureWithCommand:(SpliceKitCommand *)cmd isFavorited:(BOOL)favorited {
    [self configureWithCommand:cmd isFavorited:favorited selected:NO];
}

- (void)configureWithCommand:(SpliceKitCommand *)cmd isFavorited:(BOOL)favorited selected:(BOOL)selected {
    NSColor *accent = FCPCommandAccentColor(cmd);
    self.nameLabel.stringValue = cmd.name ?: @"";
    self.detailLabel.stringValue = cmd.detail ?: @"";
    self.categoryLabel.stringValue = cmd.categoryName.length > 0 ? [cmd.categoryName uppercaseString] : @"";
    self.shortcutLabel.stringValue = cmd.shortcut ?: @"";
    self.starLabel.stringValue = favorited ? @"★" : @"";

    NSImage *symbol = [NSImage imageWithSystemSymbolName:FCPCommandSymbolName(cmd) accessibilityDescription:cmd.name];
    self.iconView.image = symbol;
    self.iconView.contentTintColor = accent;
    self.iconPlate.layer.backgroundColor = [accent colorWithAlphaComponent:0.10].CGColor;
    self.iconPlate.layer.borderColor = [accent colorWithAlphaComponent:0.18].CGColor;
    self.iconPlate.layer.borderWidth = 1.0;

    if (selected) {
        self.cardView.layer.backgroundColor = FCPPaletteColor(0.16, 0.20, 0.36, 0.58).CGColor;
        self.cardView.layer.borderColor = FCPPaletteColor(0.72, 0.84, 1.0, 0.22).CGColor;
        self.cardView.layer.shadowColor = FCPPaletteColor(0.20, 0.30, 0.60, 0.36).CGColor;
        self.cardView.layer.shadowOpacity = 0.28;
        self.cardView.layer.shadowRadius = 10.0;
        self.cardView.layer.shadowOffset = CGSizeZero;
    } else {
        self.cardView.layer.backgroundColor = FCPPaletteColor(0.04, 0.05, 0.07, 0.42).CGColor;
        self.cardView.layer.borderColor = FCPPaletteColor(1.0, 1.0, 1.0, 0.08).CGColor;
        self.cardView.layer.shadowOpacity = 0.0;
    }
    self.needsDisplay = YES;
}

@end

@implementation FCPAIResultRowView

- (instancetype)initWithFrame:(NSRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        _iconPlate = [[NSView alloc] initWithFrame:NSZeroRect];
        _iconPlate.wantsLayer = YES;
        _iconPlate.layer.cornerRadius = 13.0;
        _iconPlate.layer.masksToBounds = YES;
        _iconPlate.layer.backgroundColor = FCPPaletteColor(0.53, 0.61, 0.99, 0.18).CGColor;
        _iconPlate.layer.borderColor = FCPPaletteColor(0.72, 0.79, 1.0, 0.22).CGColor;
        _iconPlate.layer.borderWidth = 1.0;
        _iconPlate.translatesAutoresizingMaskIntoConstraints = NO;

        _iconView = [[NSImageView alloc] initWithFrame:NSZeroRect];
        _iconView.symbolConfiguration = [NSImageSymbolConfiguration configurationWithPointSize:15 weight:NSFontWeightSemibold];
        _iconView.image = [NSImage imageWithSystemSymbolName:@"sparkles" accessibilityDescription:@"AI"];
        _iconView.contentTintColor = FCPPaletteColor(0.86, 0.90, 1.0, 0.92);
        _iconView.translatesAutoresizingMaskIntoConstraints = NO;

        _spinner = [[NSProgressIndicator alloc] initWithFrame:NSZeroRect];
        _spinner.style = NSProgressIndicatorStyleSpinning;
        _spinner.controlSize = NSControlSizeSmall;
        _spinner.translatesAutoresizingMaskIntoConstraints = NO;

        _label = [NSTextField wrappingLabelWithString:@""];
        _label.font = [NSFont systemFontOfSize:12 weight:NSFontWeightSemibold];
        _label.textColor = FCPPaletteColor(0.88, 0.92, 0.99, 0.92);
        _label.translatesAutoresizingMaskIntoConstraints = NO;
        _label.maximumNumberOfLines = 0;
        _label.cell.truncatesLastVisibleLine = YES;
        [_label setContentCompressionResistancePriority:1 forOrientation:NSLayoutConstraintOrientationHorizontal];

        [self addSubview:_iconPlate];
        [_iconPlate addSubview:_iconView];
        [_iconPlate addSubview:_spinner];
        [self addSubview:_label];

        [NSLayoutConstraint activateConstraints:@[
            [_iconPlate.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:22.0],
            [_iconPlate.topAnchor constraintEqualToAnchor:self.topAnchor constant:10.0],
            [_iconPlate.widthAnchor constraintEqualToConstant:34.0],
            [_iconPlate.heightAnchor constraintEqualToConstant:34.0],

            [_iconView.centerXAnchor constraintEqualToAnchor:_iconPlate.centerXAnchor],
            [_iconView.centerYAnchor constraintEqualToAnchor:_iconPlate.centerYAnchor],
            [_iconView.widthAnchor constraintEqualToConstant:18.0],
            [_iconView.heightAnchor constraintEqualToConstant:18.0],

            [_spinner.centerXAnchor constraintEqualToAnchor:_iconPlate.centerXAnchor],
            [_spinner.centerYAnchor constraintEqualToAnchor:_iconPlate.centerYAnchor],

            [_label.leadingAnchor constraintEqualToAnchor:_iconPlate.trailingAnchor constant:12.0],
            [_label.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-24.0],
            [_label.topAnchor constraintEqualToAnchor:self.topAnchor constant:10.0],
            [_label.bottomAnchor constraintLessThanOrEqualToAnchor:self.bottomAnchor constant:-10.0],
        ]];
    }
    return self;
}

@end

@implementation FCPSeparatorRowView

- (instancetype)initWithFrame:(NSRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        NSBox *line = [[NSBox alloc] initWithFrame:NSZeroRect];
        line.boxType = NSBoxSeparator;
        line.borderColor = FCPPaletteColor(1.0, 1.0, 1.0, 0.08);
        line.translatesAutoresizingMaskIntoConstraints = NO;
        [self addSubview:line];
        [NSLayoutConstraint activateConstraints:@[
            [line.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:30.0],
            [line.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-30.0],
            [line.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
        ]];
    }
    return self;
}

@end
