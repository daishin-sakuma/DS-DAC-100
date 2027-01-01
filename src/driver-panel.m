// DS-DAC-100 Settings: edits the driver's settings ('dcst') against its
// schema (DriverSettings.plist) and shows its diagnostics counters.
#import <AppKit/AppKit.h>
#import "driver-client.h"
#import "panel-apply.h"
#import "driver-settings.h"
#import "driver-dsp.h"
#import "panel-controls.h"
#import "panel-equalizer.h"
#import "panel-theme.h"
#include <math.h>

static NSTextField *textLabel(NSString *value, CGFloat size, NSFontWeight weight) {
    NSTextField *label = [NSTextField wrappingLabelWithString:value];
    label.font = panelFont(size, weight);
    label.textColor = panelColor(PaletteForeground);
    return label;
}

// A dictionary property of the driver; nil without the driver.
static NSDictionary *readProperty(AudioObjectID object, AudioObjectPropertySelector selector) {
    id result = DSDACCopyDriverProperty(object, selector);
    return [result isKindOfClass:NSDictionary.class] ? result : nil;
}

@interface Panel : NSObject <NSApplicationDelegate, NSSearchFieldDelegate, NSTextFieldDelegate, NSTextViewDelegate>
@property NSWindow *window;
@property NSStackView *rows;
@property NSScrollView *scroll;
@property NSSearchField *search;
@property NSTextField *heading;
@property NSTextField *summary;
@property NSButton *applyButton;
@property NSMenu *presetMenu;
@property NSArray<NSString *> *groups;
@property NSMutableArray<NSButton *> *navigation;
@property NSString *group;
@property NSInteger equalizerBand;
@property EQResponseView *equalizerGraph;
@property NSTextField *equalizerReadout;
@property PanelSegments *equalizerTabs;
@property double halRate;
@property NSString *query;
@property NSTextField *status;
@property NSTextField *diagnostics;
@property NSArray<NSDictionary *> *schema;
@property NSMutableDictionary *draft;
// Counts Apply: a wait for storage belongs to one of them.
@property NSUInteger applySerial;
// The driver's settings the draft was made from (nil when they were not read,
// or after Reset or Import, which replace every item). Apply sends only what
// changed since, over the driver's settings of the moment; without a baseline
// it sends the whole draft.
@property NSDictionary *baseline;
@property NSMutableDictionary<NSString *, NSView *> *controls;
@property NSMapTable<NSTextField *, SettingSlider *> *sliders;
@end

@implementation Panel
- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    (void)notification;
    registerPanelFonts();
    self.schema = DSDACSettingsSchema(NSBundle.mainBundle);
    self.draft = [DSDACSanitizeSettings(nil, self.schema) mutableCopy];
    self.controls = [NSMutableDictionary dictionary];
    self.sliders = [NSMapTable strongToStrongObjectsMapTable];
    NSMutableOrderedSet<NSString *> *groups = [NSMutableOrderedSet orderedSet];
    for (NSDictionary *item in self.schema) {
        NSString *group = item[@"group"];
        [groups addObject:[group hasPrefix:@"EQ バンド"] ? eqSection : group];
    }
    self.groups = groups.array;
    self.group = self.groups.firstObject;
    self.query = @"";
    self.navigation = [NSMutableArray array];
    self.window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 970, 730)
        styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable |
                  NSWindowStyleMaskResizable backing:NSBackingStoreBuffered defer:NO];
    self.window.title = @"DS-DAC-100設定パネル";
    self.window.minSize = NSMakeSize(750, 540);
    self.window.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
    self.window.frameAutosaveName = @"DSDACSettingsWorkspace";
    NSView *content = self.window.contentView;
    panelSurfaceStyle(content, PaletteBackground, 0, 0);

    NSScrollView *navigationScroll = [self makeSidebar];
    NSView *layout = [self makeWorkspace];

    NSBox *divider = [NSBox new];
    divider.boxType = NSBoxSeparator;
    divider.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:navigationScroll];
    [content addSubview:divider];
    [content addSubview:layout];
    [NSLayoutConstraint activateConstraints:@[
        [navigationScroll.leadingAnchor constraintEqualToAnchor:content.leadingAnchor],
        [navigationScroll.topAnchor constraintEqualToAnchor:content.topAnchor],
        [navigationScroll.bottomAnchor constraintEqualToAnchor:content.bottomAnchor],
        [navigationScroll.widthAnchor constraintEqualToConstant:208],
        [divider.leadingAnchor constraintEqualToAnchor:navigationScroll.trailingAnchor],
        [divider.widthAnchor constraintEqualToConstant:1],
        [divider.topAnchor constraintEqualToAnchor:content.topAnchor],
        [divider.bottomAnchor constraintEqualToAnchor:content.bottomAnchor],
        [layout.leadingAnchor constraintEqualToAnchor:divider.trailingAnchor],
        [layout.trailingAnchor constraintEqualToAnchor:content.trailingAnchor],
        [layout.topAnchor constraintEqualToAnchor:content.topAnchor],
        [layout.bottomAnchor constraintEqualToAnchor:content.bottomAnchor]
    ]];
    [self installMenu];
    [self loadDriver:nil];
    [self refresh:nil];
    [NSTimer scheduledTimerWithTimeInterval:1 target:self selector:@selector(refresh:) userInfo:nil repeats:YES];
    // The timer asks the driver nothing while the window cannot be seen
    // (see refresh:); the line is brought up to date as it comes back.
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(visibilityChanged:)
        name:NSWindowDidChangeOcclusionStateNotification object:self.window];
    if (![self.window setFrameUsingName:@"DSDACSettingsWorkspace"]) [self.window center];
    [self.window makeKeyAndOrderFront:nil];
    [self.window makeFirstResponder:nil];
    [NSApp activateIgnoringOtherApps:YES];
}

// The search field and the section list, scrolling.
- (NSScrollView *)makeSidebar {
    NSStackView *sidebar = [self stackWithSpacing:3];
    panelSurfaceStyle(sidebar, PaletteSurface, 0, 0);
    sidebar.edgeInsets = NSEdgeInsetsMake(16, 14, 16, 14);
    self.search = [[NSSearchField alloc] initWithFrame:NSZeroRect];
    self.search.font = panelFont(13, NSFontWeightMedium);
    NSSearchFieldCell *searchCell = (NSSearchFieldCell *)self.search.cell;
    NSImage *searchIcon = panelHeroIcon(@"magnifying-glass", 15);
    NSImage *clearIcon = panelHeroIcon(@"x-mark", 13);
    if (searchIcon) searchCell.searchButtonCell.image = searchIcon;
    if (clearIcon) searchCell.cancelButtonCell.image = clearIcon;
    self.search.placeholderString = @"設定を検索";
    self.search.delegate = self;
    self.search.sendsSearchStringImmediately = YES;
    self.search.target = self;
    self.search.action = @selector(searchChanged:);
    if (@available(macOS 11.0, *)) self.search.controlSize = NSControlSizeLarge;
    self.search.toolTip = @"⌘F で検索";
    [sidebar addArrangedSubview:self.search];
    [self.search.widthAnchor constraintEqualToConstant:180].active = YES;
    [sidebar setCustomSpacing:14 afterView:self.search];
    for (NSString *group in self.groups) {
        NSButton *button = [NSButton buttonWithTitle:group target:self action:@selector(changeSection:)];
        [button setButtonType:NSButtonTypePushOnPushOff];
        button.bordered = NO;
        button.wantsLayer = YES;
        button.layer.cornerRadius = 4;
        button.alignment = NSTextAlignmentLeft;
        button.font = panelFont(12, NSFontWeightMedium);
        NSMutableParagraphStyle *indent = [NSMutableParagraphStyle new];
        indent.firstLineHeadIndent = 9;
        button.attributedTitle = [[NSAttributedString alloc] initWithString:group attributes:@{
            NSFontAttributeName:button.font, NSParagraphStyleAttributeName:indent
        }];
        [sidebar addArrangedSubview:button];
        [button.widthAnchor constraintEqualToAnchor:self.search.widthAnchor].active = YES;
        [button.heightAnchor constraintEqualToConstant:28].active = YES;
        [self.navigation addObject:button];
        if ([group isEqual:@"補正FIR"] || [group isEqual:eqSection] || [group isEqual:@"USB転送・復帰"])
            [sidebar setCustomSpacing:10 afterView:button];
    }
    NSScrollView *navigationScroll = [NSScrollView new];
    navigationScroll.documentView = sidebar;
    navigationScroll.hasVerticalScroller = YES;
    navigationScroll.autohidesScrollers = YES;
    navigationScroll.backgroundColor = panelColor(PaletteSurface);
    navigationScroll.translatesAutoresizingMaskIntoConstraints = NO;
    [sidebar.topAnchor constraintEqualToAnchor:navigationScroll.contentView.topAnchor].active = YES;
    [sidebar.leadingAnchor constraintEqualToAnchor:navigationScroll.contentView.leadingAnchor].active = YES;
    [sidebar.widthAnchor constraintEqualToConstant:208].active = YES;
    return navigationScroll;
}

// The heading, the settings rows, the diagnostics and status lines and the actions.
- (NSView *)makeWorkspace {
    NSView *layout = [NSView new];
    layout.translatesAutoresizingMaskIntoConstraints = NO;
    NSStackView *header = [self stackWithSpacing:5];
    NSStackView *footer = [self stackWithSpacing:7];
    self.heading = textLabel(@"", 24, NSFontWeightSemibold);
    self.summary = textLabel(@"", 11, NSFontWeightMedium);
    self.summary.textColor = panelColor(PaletteSecondary);
    [header addArrangedSubview:self.heading];
    [header addArrangedSubview:self.summary];
    self.scroll = [NSScrollView new];
    self.scroll.translatesAutoresizingMaskIntoConstraints = NO;
    self.scroll.hasVerticalScroller = YES;
    self.scroll.autohidesScrollers = YES;
    self.scroll.borderType = NSNoBorder;
    self.scroll.backgroundColor = panelColor(PaletteSurface);
    panelSurfaceStyle(self.scroll, PaletteSurface, 8, PaletteMuted);
    self.scroll.layer.masksToBounds = YES;
    [layout addSubview:header];
    [layout addSubview:self.scroll];
    [layout addSubview:footer];
    [NSLayoutConstraint activateConstraints:@[
        [header.topAnchor constraintEqualToAnchor:layout.topAnchor constant:19],
        [header.leadingAnchor constraintEqualToAnchor:layout.leadingAnchor constant:22],
        [self.scroll.topAnchor constraintEqualToAnchor:header.bottomAnchor constant:11],
        [self.scroll.leadingAnchor constraintEqualToAnchor:header.leadingAnchor],
        [self.scroll.trailingAnchor constraintEqualToAnchor:layout.trailingAnchor constant:-22],
        [self.scroll.bottomAnchor constraintEqualToAnchor:footer.topAnchor constant:-10],
        [footer.leadingAnchor constraintEqualToAnchor:self.scroll.leadingAnchor],
        [footer.trailingAnchor constraintEqualToAnchor:self.scroll.trailingAnchor],
        [footer.bottomAnchor constraintEqualToAnchor:layout.bottomAnchor constant:-14]
    ]];
    self.diagnostics = textLabel(@"", 11, NSFontWeightMedium);
    self.diagnostics.textColor = panelColor(PaletteSecondary);
    self.status = textLabel(@"", 11, NSFontWeightMedium);
    for (NSTextField *line in @[self.diagnostics, self.status]) {
        [footer addArrangedSubview:line];
        [line.widthAnchor constraintEqualToAnchor:self.scroll.widthAnchor].active = YES;
    }
    PanelButton *presets = panelButton(@"設定ファイルと復元", self, @selector(openPresetMenu:));
    presets.image = panelHeroIcon(@"chevron-down", 13);
    presets.imagePosition = NSImageTrailing;
    presets.accessibilityLabel = @"設定ファイルと復元";
    [presets.heightAnchor constraintEqualToConstant:32].active = YES;
    [presets.widthAnchor constraintEqualToConstant:148].active = YES;
    self.presetMenu = [NSMenu new];
    NSArray *commands = @[@"開く…", @"保存…", @"ドライバから再読み込み", @"初期値に戻す"];
    SEL selectors[] = {@selector(importSettings:), @selector(exportSettings:),
                       @selector(loadDriver:), @selector(reset:)};
    for (NSUInteger i = 0; i < commands.count; ++i) {
        NSMenuItem *item = [self.presetMenu addItemWithTitle:commands[i] action:selectors[i] keyEquivalent:@""];
        item.target = self;
    }
    self.applyButton = [NSButton buttonWithTitle:@"次回再生に適用" target:self action:@selector(apply:)];
    self.applyButton.bordered = NO;
    panelSurfaceStyle(self.applyButton, PaletteForeground, 6, 0);
    NSMutableParagraphStyle *center = [NSMutableParagraphStyle new];
    center.alignment = NSTextAlignmentCenter;
    self.applyButton.attributedTitle = [[NSAttributedString alloc] initWithString:self.applyButton.title
        attributes:@{NSFontAttributeName:panelFont(13, NSFontWeightSemibold),
                     NSForegroundColorAttributeName:panelColor(PaletteBackground), NSParagraphStyleAttributeName:center}];
    [self.applyButton.widthAnchor constraintEqualToConstant:132].active = YES;
    [self.applyButton.heightAnchor constraintEqualToConstant:32].active = YES;
    self.applyButton.toolTip = @"⌘Return";
    self.applyButton.keyEquivalent = @"\r";
    self.applyButton.keyEquivalentModifierMask = NSEventModifierFlagCommand;
    NSView *spacer = [NSView new];
    NSStackView *actions = [NSStackView stackViewWithViews:@[presets, spacer, self.applyButton]];
    actions.distribution = NSStackViewDistributionFill;
    [spacer setContentHuggingPriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];
    [footer addArrangedSubview:actions];
    [actions.widthAnchor constraintEqualToAnchor:self.scroll.widthAnchor].active = YES;
    return layout;
}

// The About window, with the licences of this app, its font and its icons
// (Licenses.txt, put together by the Makefile).
- (void)showAbout:(id)sender {
    NSURL *url = [NSBundle.mainBundle URLForResource:@"Licenses" withExtension:@"txt"];
    NSString *text = url ? [NSString stringWithContentsOfURL:url encoding:NSUTF8StringEncoding error:NULL] : nil;
    NSDictionary *attributes = @{NSFontAttributeName: [NSFont monospacedSystemFontOfSize:10 weight:NSFontWeightRegular],
                                 NSForegroundColorAttributeName: NSColor.labelColor};
    NSAttributedString *credits = [[NSAttributedString alloc] initWithString:text ?: @"" attributes:attributes];
    [NSApp orderFrontStandardAboutPanelWithOptions:@{NSAboutPanelOptionCredits: credits}];
}

- (void)installMenu {
    NSMenu *menu = [NSMenu new];
    NSMenuItem *app = [NSMenuItem new], *edit = [NSMenuItem new];
    [menu addItem:app];
    [menu addItem:edit];
    app.submenu = [[NSMenu alloc] initWithTitle:@"DS-DAC-100"];
    NSMenuItem *about = [app.submenu addItemWithTitle:@"DS-DAC-100設定パネルについて" action:@selector(showAbout:) keyEquivalent:@""];
    about.target = self;
    [app.submenu addItem:NSMenuItem.separatorItem];
    [app.submenu addItemWithTitle:@"終了" action:@selector(terminate:) keyEquivalent:@"q"];
    edit.submenu = [[NSMenu alloc] initWithTitle:@"編集"];
    [edit.submenu addItemWithTitle:@"カット" action:@selector(cut:) keyEquivalent:@"x"];
    [edit.submenu addItemWithTitle:@"コピー" action:@selector(copy:) keyEquivalent:@"c"];
    [edit.submenu addItemWithTitle:@"ペースト" action:@selector(paste:) keyEquivalent:@"v"];
    [edit.submenu addItemWithTitle:@"すべてを選択" action:@selector(selectAll:) keyEquivalent:@"a"];
    NSMenuItem *find = [edit.submenu addItemWithTitle:@"設定を検索" action:@selector(focusSearch:) keyEquivalent:@"f"];
    find.target = self;
    NSApp.mainMenu = menu;
}

- (NSStackView *)stackWithSpacing:(CGFloat)spacing {
    NSStackView *stack = [SettingsRows new];
    stack.orientation = NSUserInterfaceLayoutOrientationVertical;
    stack.alignment = NSLayoutAttributeLeading;
    stack.spacing = spacing;
    stack.distribution = NSStackViewDistributionFill;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    return stack;
}

- (BOOL)matches:(NSDictionary *)item {
    if (!self.query.length) {
        if ([self.group isEqual:eqSection])
            return [item[@"key"] hasPrefix:eqBandKey(self.equalizerBand, @"")];
        return [item[@"group"] isEqual:self.group];
    }
    NSString *category = [item[@"group"] hasPrefix:@"EQ バンド"] ? eqSection : @"";
    NSString *haystack = [NSString stringWithFormat:@"%@ %@ %@ %@ %@ %@", category, item[@"group"], item[@"title"],
        item[@"help"], item[@"key"] ?: @"", [item[@"labels"] componentsJoinedByString:@" "] ?: @""];
    for (NSString *term in [self.query componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceCharacterSet]) {
        if (term.length && [haystack rangeOfString:term options:NSCaseInsensitiveSearch |
            NSDiacriticInsensitiveSearch | NSWidthInsensitiveSearch].location == NSNotFound) return NO;
    }
    return YES;
}

// The schema's item for a setting.
- (NSDictionary *)itemForKey:(NSString *)key {
    for (NSDictionary *item in self.schema) if ([item[@"key"] isEqual:key]) return item;
    return nil;
}

- (void)updateEqualizerGraph {
    if (!self.equalizerGraph) return;
    NSMutableDictionary *values = [self.draft mutableCopy];
    for (NSString *key in self.controls) {
        if (![key hasPrefix:@"EQ"]) continue;
        NSView *view = self.controls[key];
        if ([view isKindOfClass:NSPopUpButton.class] || [view isKindOfClass:PanelSegments.class]) {
            // The value the choice stands for, as collect takes it.
            NSInteger index = [view isKindOfClass:NSPopUpButton.class] ? [(NSPopUpButton *)view indexOfSelectedItem] :
                [(PanelSegments *)view selectedSegment];
            NSArray *choices = [self itemForKey:key][@"values"];
            if (index >= 0 && (NSUInteger)index < choices.count) values[key] = choices[index];
        } else {
            NSTextField *field = (NSTextField *)view;
            NSScanner *scanner = [NSScanner scannerWithString:field.currentEditor ? field.currentEditor.string : field.stringValue];
            double value;
            if ([scanner scanDouble:&value] && scanner.isAtEnd && isfinite(value)) values[key] = @(value);
        }
    }
    self.equalizerGraph.settings = DSDACSanitizeSettings(values, self.schema);
    double rate = self.halRate > 0 ? self.halRate : 48000;
    NSInteger policy = [values[@"RatePolicy"] integerValue];
    if (policy == 1) rate = [values[@"OutputRate"] doubleValue];
    if (policy == 2) {
        const double candidates[] = {44100,48000,88200,96000,176400,192000};
        double input = rate;
        for (unsigned i=0; i<sizeof candidates/sizeof *candidates; ++i)
            if (candidates[i] >= input && fmod(candidates[i], input) == 0) rate = candidates[i];
    }
    if (policy == 3) rate = 192000;
    self.equalizerGraph.rate = rate;
    self.equalizerGraph.needsDisplay = YES;
    NSInteger band = self.equalizerGraph.band;
    NSDictionary *settings = self.equalizerGraph.settings;
    NSInteger type = [settings[eqBandKey(band, @"Type")] integerValue];
    double hz = [settings[eqBandKey(band, @"Hz")] doubleValue];
    NSString *readout = [NSString stringWithFormat:@"バンド %ld  ·  %.6g Hz", (long)band+1, hz];
    if (eqFilterHasGain(type)) {
        double gain = [settings[eqBandKey(band, @"Gain")] doubleValue];
        readout = [readout stringByAppendingFormat:@"  ·  %+.4g dB", gain];
    } else if (!type) {
        readout = [readout stringByAppendingString:@"  ·  オフ"];
    }
    self.equalizerReadout.stringValue = readout;
    self.summary.stringValue = [NSString stringWithFormat:@"5 バンド  ·  %.1f kHz  ·  %@", rate/1000,
        [values[@"Bypass"] boolValue] ? @"PCM補正バイパス中（カーブは設定時のプレビュー）" : @"EQ応答プレビュー"];
}

- (void)moveEqualizerBand:(NSInteger)band frequency:(double)frequency gain:(double)gain {
    NSString *typeKey = eqBandKey(band, @"Type");
    NSInteger type = [self.draft[typeKey] integerValue];
    if (!type) {
        type = DSDACFilterPeak;
        self.draft[typeKey] = @(type);
        [(NSPopUpButton *)self.controls[typeKey] selectItemAtIndex:type];
    }
    NSArray *parameters = eqFilterHasGain(type) ? @[@"Hz", @"Gain"] : @[@"Hz"];
    for (NSString *parameter in parameters) {
        NSString *key = eqBandKey(band, parameter);
        NSNumber *value = @([parameter isEqual:@"Hz"] ? frequency : gain);
        self.draft[key] = value;
        NSTextField *field = (NSTextField *)self.controls[key];
        field.stringValue = value.stringValue;
        [[self.sliders objectForKey:field] syncFromField];
    }
    [self markEdited:self.equalizerGraph];
}

- (void)chooseEqualizerBand:(PanelSegments *)selector {
    if (![self collect]) {
        selector.selectedSegment = self.equalizerBand;
        return;
    }
    self.equalizerBand = selector.selectedSegment;
    BOOL retainFocus = [selector.buttons containsObject:(id)self.window.firstResponder];
    [self render];
    if (retainFocus) [self.window makeFirstResponder:self.equalizerTabs.buttons[self.equalizerBand]];
}

- (void)addEqualizerGraph {
    EQResponseView *graph = [EQResponseView new];
    self.equalizerGraph = graph;
    graph.band = self.equalizerBand;
    graph.rate = 48000;
    graph.settings = self.draft;
    graph.toolTip = @"左右にドラッグで周波数、上下にドラッグでゲイン";
    graph.accessibilityLabel = @"イコライザーの周波数応答。下のバンド選択と数値欄でも調整できます。";
    panelSurfaceStyle(graph, PaletteBackground, 8, PaletteMuted);
    graph.layer.masksToBounds = YES;
    __weak Panel *panel = self;
    graph.begin = ^BOOL{ return [panel collect] && [panel.window makeFirstResponder:nil]; };
    graph.move = ^(NSInteger band, double frequency, double gain) {
        [panel moveEqualizerBand:band frequency:frequency gain:gain];
    };
    graph.finish = ^(NSInteger band) {
        if (panel.equalizerBand == band) return;
        panel.equalizerBand = band;
        [panel render];
    };
    [self.rows addArrangedSubview:graph];
    [graph.widthAnchor constraintEqualToAnchor:self.rows.widthAnchor constant:-36].active = YES;
    [graph.heightAnchor constraintEqualToConstant:184].active = YES;
    NSTextField *hint = textLabel(@"青：L→L   橙：R→R   破線：バンド単体", 11, NSFontWeightMedium);
    hint.textColor = panelColor(PaletteSecondary);
    self.equalizerReadout = textLabel(@"", 11, NSFontWeightMedium);
    self.equalizerReadout.textColor = panelColor(PaletteForeground);
    PanelSegments *tabs = [[PanelSegments alloc] initWithLabels:@[@"バンド 1", @"バンド 2", @"バンド 3", @"バンド 4", @"バンド 5"]];
    self.equalizerTabs = tabs;
    tabs.target = self;
    tabs.action = @selector(chooseEqualizerBand:);
    tabs.selectedSegment = self.equalizerBand;
    tabs.accessibilityLabel = @"編集するEQバンド";
    [self.rows setCustomSpacing:7 afterView:graph];
    NSView *spacer = [NSView new];
    [spacer setContentHuggingPriority:1 forOrientation:NSLayoutConstraintOrientationHorizontal];
    NSStackView *bandBar = [NSStackView stackViewWithViews:@[hint, spacer, self.equalizerReadout]];
    bandBar.alignment = NSLayoutAttributeCenterY;
    bandBar.distribution = NSStackViewDistributionFill;
    [self.rows addArrangedSubview:bandBar];
    [bandBar.widthAnchor constraintEqualToAnchor:self.rows.widthAnchor constant:-36].active = YES;
    [self.rows setCustomSpacing:7 afterView:bandBar];
    [self.rows addArrangedSubview:tabs];
}

// The editor for one setting, by its kind in the schema: a switch, a
// segmented choice or a menu, the FIR coefficients' text, or a number field
// with a stepper or a slider. `input` gets what the row shows when that is
// more than the editor (its scroll view, buttons or slider), else nil.
- (NSView *)editorForItem:(NSDictionary *)item input:(NSView **)input {
    NSString *key = item[@"key"];
    NSView *editor = nil;
    NSView *row = nil;
    NSArray *labels = item[@"labels"];
    BOOL fir = [item[@"kind"] isEqual:@"fir"];
    if ([labels isEqual:@[@"オフ", @"オン"]] && [item[@"values"] isEqual:@[@0, @1]]) {
        PanelSwitch *toggle = [PanelSwitch new];
        [toggle setButtonType:NSButtonTypeSwitch];
        toggle.bordered = NO;
        toggle.state = [self.draft[key] boolValue] ? NSControlStateValueOn : NSControlStateValueOff;
        editor = toggle;
    } else if (labels) {
        NSUInteger index = [item[@"values"] indexOfObject:self.draft[key]];
        BOOL groupChoice = labels.count <= 3 || [key isEqual:@"Profile"];
        if (groupChoice) {
            PanelSegments *choice = [[PanelSegments alloc] initWithLabels:labels];
            if (index != NSNotFound) choice.selectedSegment = index;
            editor = choice;
        } else {
            PanelSelect *choice = [[PanelSelect alloc] initWithFrame:NSZeroRect pullsDown:NO];
            choice.focusRingType = NSFocusRingTypeNone;
            [choice addItemsWithTitles:labels];
            choice.font = panelFont(13, NSFontWeightMedium);
            if (index != NSNotFound) [choice selectItemAtIndex:index];
            editor = choice;
        }
    } else if (fir) {
        NSScrollView *box = [CoefficientEditor scrollableTextView];
        box.hasVerticalScroller = YES;
        box.autohidesScrollers = YES;
        panelSurfaceStyle(box, PaletteBackground, 6, PaletteBorder);
        box.layer.masksToBounds = YES;
        NSTextView *text = (NSTextView *)box.documentView;
        text.string = self.draft[key];
        text.richText = NO;
        text.delegate = self;
        text.automaticQuoteSubstitutionEnabled = NO;
        text.automaticDashSubstitutionEnabled = NO;
        text.automaticTextReplacementEnabled = NO;
        text.continuousSpellCheckingEnabled = NO;
        text.textContainerInset = NSMakeSize(8, 7);
        text.font = panelFont(13, NSFontWeightMedium);
        text.backgroundColor = panelColor(PaletteBackground);
        text.textColor = panelColor(PaletteForeground);
        [box.heightAnchor constraintEqualToConstant:70].active = YES;
        editor = text;
        row = box;
    } else if (key) {
        NSTextField *field = [NSTextField textFieldWithString:[self.draft[key] description]];
        field.alignment = NSTextAlignmentRight;
        field.font = panelFont(13, NSFontWeightMedium);
        field.backgroundColor = panelColor(PaletteBackground);
        field.textColor = panelColor(PaletteForeground);
        field.delegate = self;
        [field.widthAnchor constraintEqualToConstant:82].active = YES;
        editor = field;
        BOOL integer = [item[@"integer"] boolValue];
        double minimum = [item[@"min"] doubleValue], maximum = [item[@"max"] doubleValue];
        if (integer && maximum-minimum <= 32) {
            PanelButton *minus = panelIconButton(@"minus", @"−", self, @selector(stepChanged:));
            PanelButton *plus = panelIconButton(@"plus", @"+", self, @selector(stepChanged:));
            for (PanelButton *button in @[minus, plus]) {
                button.setting = item;
                [button.widthAnchor constraintEqualToConstant:27].active = YES;
            }
            minus.step = -1;
            plus.step = 1;
            minus.accessibilityLabel = [NSString stringWithFormat:@"%@を1減らす", item[@"title"]];
            plus.accessibilityLabel = [NSString stringWithFormat:@"%@を1増やす", item[@"title"]];
            row = [NSStackView stackViewWithViews:@[minus, field, plus]];
            ((NSStackView *)row).spacing = 3;
        } else {
            SettingSlider *slider = [SettingSlider new];
            slider.cell = [SettingSliderCell new];
            slider.field = field;
            slider.lower = minimum;
            slider.upper = maximum;
            slider.logarithmic = minimum > 0 && ([key hasSuffix:@"Hz"] || [key hasSuffix:@"Q"] || [key isEqual:@"RingFrames"]);
            slider.quantum = integer || [key hasSuffix:@"Hz"] ? 1 : ([key hasPrefix:@"Matrix"] || [key hasSuffix:@"Q"]) ? .01 : .1;
            slider.minValue = slider.logarithmic ? 0 : minimum;
            slider.maxValue = slider.logarithmic ? 1 : maximum;
            slider.continuous = YES;
            slider.accessibilityLabel = item[@"title"];
            slider.toolTip = [NSString stringWithFormat:@"%@ 〜 %@%@", item[@"min"], item[@"max"],
                slider.logarithmic ? @" · 対数目盛" : @""];
            [slider syncFromField];
            slider.target = self;
            slider.action = @selector(sliderChanged:);
            [slider.widthAnchor constraintEqualToConstant:120].active = YES;
            [self.sliders setObject:slider forKey:field];
            row = [NSStackView stackViewWithViews:@[slider, field]];
        }
    }
    *input = row;
    return editor;
}

- (void)render {
    [self.controls removeAllObjects];
    [self.sliders removeAllObjects];
    self.equalizerGraph = nil;
    self.equalizerReadout = nil;
    self.equalizerTabs = nil;
    for (NSButton *button in self.navigation) {
        BOOL selected = !self.query.length && [button.title isEqual:self.group];
        button.state = selected ? NSControlStateValueOn : NSControlStateValueOff;
        button.layer.backgroundColor = selected ? panelColor(PaletteBorder).CGColor : nil;
    }
    self.heading.stringValue = self.query.length ? @"検索結果" : self.group ?: @"設定";
    self.rows = [self stackWithSpacing:1];
    self.rows.edgeInsets = NSEdgeInsetsMake(3, 18, 3, 18);
    self.scroll.documentView = self.rows;
    NSClipView *clip = self.scroll.contentView;
    [NSLayoutConstraint activateConstraints:@[
        [self.rows.topAnchor constraintEqualToAnchor:clip.topAnchor],
        [self.rows.leadingAnchor constraintEqualToAnchor:clip.leadingAnchor],
        [self.rows.widthAnchor constraintEqualToAnchor:clip.widthAnchor]
    ]];
    if (!self.query.length && [self.group isEqual:eqSection]) [self addEqualizerGraph];
    BOOL compactEQ = self.equalizerGraph != nil;
    NSUInteger shown = 0;
    for (NSDictionary *item in self.schema) {
        if (![self matches:item]) continue;
        if (shown++ && !compactEQ) {
            NSBox *divider = [NSBox new];
            divider.boxType = NSBoxSeparator;
            [self.rows addArrangedSubview:divider];
            [divider.widthAnchor constraintEqualToAnchor:self.rows.widthAnchor constant:-36].active = YES;
        }
        NSString *key = item[@"key"];
        NSArray *labels = item[@"labels"];
        BOOL fir = [item[@"kind"] isEqual:@"fir"];
        NSView *input = nil;
        NSView *editor = [self editorForItem:item input:&input];
        if (!input) input = editor;
        NSStackView *card = [self stackWithSpacing:5];
        CGFloat inset = compactEQ ? 2 : 9;
        card.edgeInsets = NSEdgeInsetsMake(inset, 0, inset, 0);
        if (self.query.length) {
            NSTextField *category = textLabel(item[@"group"], 11, NSFontWeightMedium);
            category.textColor = panelColor(PaletteSecondary);
            [card addArrangedSubview:category];
        }
        NSTextField *title = textLabel(item[@"title"], 13, NSFontWeightSemibold);
        title.toolTip = item[@"help"];
        NSView *space = [NSView new];
        NSMutableArray<NSView *> *lineViews = [NSMutableArray arrayWithArray:@[title, space]];
        if (input && !fir) [lineViews addObject:input];
        if (editor) {
            PanelButton *restore = panelIconButton(@"arrow-uturn-left", @"↺", self, @selector(restoreItem:));
            restore.ghost = YES;
            restore.contentTintColor = panelColor(PaletteSecondary);
            restore.setting = item;
            NSString *label = [NSString stringWithFormat:@"%@を初期値に戻す", item[@"title"]];
            restore.accessibilityLabel = label;
            restore.toolTip = [NSString stringWithFormat:@"%@（%@）", label,
                [item[@"default"] description].length ? item[@"default"] : @"空欄"];
            [restore.widthAnchor constraintEqualToConstant:32].active = YES;
            [lineViews addObject:restore];
        }
        NSStackView *line = [NSStackView stackViewWithViews:lineViews];
        line.alignment = NSLayoutAttributeCenterY;
        line.spacing = 8;
        line.distribution = NSStackViewDistributionFill;
        [space setContentHuggingPriority:1 forOrientation:NSLayoutConstraintOrientationHorizontal];
        [card addArrangedSubview:line];
        [line.widthAnchor constraintEqualToAnchor:card.widthAnchor].active = YES;
        if (editor) {
            self.controls[key] = editor;
            if (labels) {
                ((NSControl *)editor).target = self;
                ((NSControl *)editor).action = @selector(markEdited:);
            }
            editor.accessibilityLabel = item[@"title"];
            editor.toolTip = item[@"help"];
            if (fir) {
                [card addArrangedSubview:input];
                [input.widthAnchor constraintEqualToAnchor:card.widthAnchor].active = YES;
            }
        }
        [self.rows addArrangedSubview:card];
        [card.widthAnchor constraintEqualToAnchor:self.rows.widthAnchor constant:-36].active = YES;
        if (compactEQ) continue;
        NSMutableParagraphStyle *paragraph = [NSMutableParagraphStyle new];
        paragraph.lineSpacing = 2;
        paragraph.lineBreakMode = NSLineBreakByWordWrapping;
        NSTextField *description = textLabel(@"", 12, NSFontWeightRegular);
        description.attributedStringValue = [[NSAttributedString alloc] initWithString:item[@"help"] attributes:@{
            NSFontAttributeName:description.font, NSForegroundColorAttributeName:panelColor(PaletteSecondary),
            NSParagraphStyleAttributeName:paragraph
        }];
        [card addArrangedSubview:description];
        [description.widthAnchor constraintEqualToAnchor:card.widthAnchor].active = YES;
        if (item[@"min"]) {
            NSString *range = [NSString stringWithFormat:@"範囲 %@ 〜 %@   ·   初期値 %@",
                               item[@"min"], item[@"max"], item[@"default"]];
            NSTextField *metadata = textLabel(range, 11, NSFontWeightMedium);
            metadata.textColor = panelColor(PaletteSecondary);
            [card addArrangedSubview:metadata];
        }
    }
    self.summary.stringValue = shown ? [NSString stringWithFormat:@"%lu 項目", (unsigned long)shown] : @"一致する設定がありません";
    [self updateEqualizerGraph];
    [clip scrollToPoint:NSZeroPoint];
    [self.scroll reflectScrolledClipView:clip];
}

- (void)openPresetMenu:(NSButton *)sender {
    NSRect bounds = sender.bounds;
    CGFloat below = sender.isFlipped ? NSMaxY(bounds) + 4 : NSMinY(bounds) - 4;
    [self.presetMenu popUpMenuPositioningItem:nil atLocation:NSMakePoint(NSMinX(bounds), below) inView:sender];
}

- (void)markEdited:(id)sender {
    (void)sender;
    self.status.textColor = panelColor(PaletteSecondary);
    self.status.stringValue = @"編集済み · 次回再生に適用できます";
    [self updateEqualizerGraph];
}

- (void)sliderChanged:(SettingSlider *)slider {
    [slider syncToField];
    [self markEdited:slider];
}

- (void)stepChanged:(PanelButton *)button {
    NSTextField *field = (NSTextField *)self.controls[button.setting[@"key"]];
    NSString *text = field.currentEditor ? field.currentEditor.string : field.stringValue;
    NSScanner *scanner = [NSScanner scannerWithString:text];
    NSInteger value;
    if (![scanner scanInteger:&value] || !scanner.isAtEnd) value = [button.setting[@"default"] integerValue];
    NSInteger low = [button.setting[@"min"] integerValue], high = [button.setting[@"max"] integerValue];
    value = MIN(high, MAX(low, value));
    [self.window makeFirstResponder:button];
    field.integerValue = MIN(high, MAX(low, value + button.step));
    [self markEdited:button];
}

- (void)restoreItem:(PanelButton *)button {
    NSDictionary *item = button.setting;
    NSView *editor = self.controls[item[@"key"]];
    id value = item[@"default"];
    NSInteger index = item[@"values"] ? [item[@"values"] indexOfObject:value] : NSNotFound;
    [self.window makeFirstResponder:button];
    if ([editor isKindOfClass:PanelSwitch.class]) {
        [(PanelSwitch *)editor setState:[value boolValue] ? NSControlStateValueOn : NSControlStateValueOff];
    } else if ([editor isKindOfClass:PanelSegments.class]) {
        [(PanelSegments *)editor setSelectedSegment:index];
    } else if ([editor isKindOfClass:NSPopUpButton.class]) {
        [(NSPopUpButton *)editor selectItemAtIndex:index];
    } else if ([editor isKindOfClass:NSTextView.class]) {
        [(NSTextView *)editor setString:value];
    } else if ([editor isKindOfClass:NSTextField.class]) {
        NSTextField *field = (NSTextField *)editor;
        field.stringValue = [value description];
        [[self.sliders objectForKey:field] syncFromField];
    }
    [self markEdited:button];
}

- (BOOL)collect {
    self.status.textColor = panelColor(PaletteSecondary);
    NSMutableDictionary *updated = [self.draft mutableCopy];
    for (NSDictionary *item in self.schema) {
        NSString *key = item[@"key"];
        NSView *editor = key ? self.controls[key] : nil;
        if (!editor) continue;
        if ([editor isKindOfClass:PanelSwitch.class]) {
            updated[key] = @([(NSSwitch *)editor state] == NSControlStateValueOn ? 1 : 0);
        } else if ([editor isKindOfClass:PanelSegments.class]) {
            NSInteger index = [(PanelSegments *)editor selectedSegment];
            if (index >= 0) updated[key] = item[@"values"][index];
        } else if ([editor isKindOfClass:NSPopUpButton.class]) {
            NSInteger index = [(NSPopUpButton *)editor indexOfSelectedItem];
            if (index >= 0) updated[key] = item[@"values"][index];
        } else if ([item[@"kind"] isEqual:@"fir"]) {
            updated[key] = [(NSTextView *)editor string];
        } else {
            NSTextField *field = (NSTextField *)editor;
            NSScanner *scanner = [NSScanner scannerWithString:field.currentEditor ? field.currentEditor.string : field.stringValue];
            double value;
            if (![scanner scanDouble:&value] || !scanner.isAtEnd || !isfinite(value)) {
                self.status.textColor = panelColor(PaletteDestructive);
                self.status.stringValue = [NSString stringWithFormat:@"「%@」に数値を入力してください。", item[@"title"]];
                return NO;
            }
            updated[key] = @(value);
        }
    }
    NSDictionary *validated = DSDACSanitizeSettings(updated, self.schema);
    if (![validated isEqualToDictionary:updated]) {
        for (NSDictionary *item in self.schema) {
            NSString *key = item[@"key"];
            if (key && ![validated[key] isEqual:updated[key]]) {
                self.status.textColor = panelColor(PaletteDestructive);
                self.status.stringValue = [NSString stringWithFormat:@"「%@」の設定範囲または入力形式を確認してください。", item[@"title"]];
                break;
            }
        }
        return NO;
    }
    self.draft = updated;
    return YES;
}

- (void)changeSection:(NSButton *)sender {
    if (![self collect]) {
        sender.state = !self.query.length && [sender.title isEqual:self.group] ? NSControlStateValueOn : NSControlStateValueOff;
        return;
    }
    self.group = sender.title;
    self.query = @"";
    self.search.stringValue = @"";
    self.status.stringValue = @"";
    [self render];
}

- (void)focusSearch:(id)sender {
    (void)sender;
    [self.window makeFirstResponder:self.search];
    [self.search selectText:nil];
}

- (void)searchChanged:(id)sender {
    (void)sender;
    NSString *query = [self.search.stringValue stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if ([query isEqual:self.query]) return;
    // An invalid value is still in a field (collect shows why). Keep the search
    // box on the filter actually shown, so the two never disagree.
    if (![self collect]) {
        self.search.stringValue = self.query ?: @"";
        return;
    }
    self.query = query;
    self.status.stringValue = @"";
    [self render];
}

- (void)controlTextDidChange:(NSNotification *)notification {
    if (notification.object == self.search) [self searchChanged:self.search];
    else [self markEdited:notification.object];
}

- (void)textDidChange:(NSNotification *)notification {
    [self markEdited:notification.object];
}

- (void)controlTextDidEndEditing:(NSNotification *)notification {
    NSTextField *field = notification.object;
    if (field == self.search) return;
    // Only a number moves the slider: text that is not one reads as 0, and
    // the slider would jump there while the field still shows the text.
    NSScanner *scanner = [NSScanner scannerWithString:field.stringValue];
    double value;
    if ([scanner scanDouble:&value] && scanner.isAtEnd && isfinite(value)) [[self.sliders objectForKey:field] syncFromField];
}

- (void)loadDriver:(id)sender {
    (void)sender;
    NSDictionary *settings = readProperty(DSDACDriverObject(), DSDACSettingsProperty);
    if (settings) {
        self.baseline = DSDACSanitizeSettings(settings, self.schema);
        self.draft = [settingsWithUpdatedEQDefaults(self.baseline, self.schema) mutableCopy];
    }
    self.status.textColor = panelColor(PaletteSecondary);
    self.status.stringValue = settings ? @"ドライバに保存された設定を読み込みました。" :
        @"設定対応ドライバと通信できません。オフラインで編集や保存ができます。";
    [self render];
}

- (void)reset:(id)sender {
    (void)sender;
    self.draft = [DSDACSanitizeSettings(nil, self.schema) mutableCopy];
    // Every item is meant, also those that equal what the panel read before:
    // Apply sends the whole draft.
    self.baseline = nil;
    [self render];
    self.status.textColor = panelColor(PaletteSecondary);
    self.status.stringValue = @"編集内容を初期値に戻しました。反映するには適用してください。";
}

// The titles of settings, for a message that names them.
- (NSString *)titlesOf:(NSArray<NSString *> *)keys {
    NSMutableArray *titles = [NSMutableArray array];
    for (NSString *key in keys) {
        NSString *title = key;
        for (NSDictionary *item in self.schema) if ([item[@"key"] isEqual:key] && item[@"title"]) title = item[@"title"];
        [titles addObject:title];
    }
    return [titles componentsJoinedByString:@"、"];
}

- (void)showStatus:(NSString *)text failed:(BOOL)failed {
    self.status.textColor = panelColor(failed ? PaletteDestructive : PaletteSecondary);
    self.status.stringValue = text;
}

// Apply (panel-apply.h has the rules). A set the driver did not take, or
// took differently, never replaces the draft: the edits stay for another try.
- (void)apply:(id)sender {
    (void)sender;
    if (![self collect]) return;
    ++self.applySerial;   // an earlier Apply's wait for storage ends
    AudioObjectID object = DSDACDriverObject();
    AudioObjectPropertyAddress address = {DSDACSettingsProperty, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    if (!object) {
        [self showStatus:@"ドライバと通信できません。編集内容は残っています。" failed:YES];
        return;
    }
    // Send what was changed here since the driver's settings were read, over
    // the settings the driver holds now. They may have changed since: right
    // after Core Audio starts, the driver loads its stored settings after
    // this panel may have read the defaults, and another panel may have
    // applied. The rest of this draft would put the old values back. (The
    // read and the set are two calls: a set by another panel between them is
    // seen below, for the items this panel meant.)
    NSDictionary *read = readProperty(object, DSDACSettingsProperty);
    NSDictionary *current = read ? DSDACSanitizeSettings(read, self.schema) : nil;
    NSDictionary *proposed = DSDACApplyProposal(self.draft, self.baseline, current);
    if (!proposed) {
        [self showStatus:@"ドライバの現在の設定を読み取れなかったので、何も送っていません。編集内容は残っています。もう一度「適用」を押してください。" failed:YES];
        return;
    }
    CFPropertyListRef value = (__bridge CFPropertyListRef)proposed;
    OSStatus status = AudioObjectSetPropertyData(object, &address, 0, NULL, sizeof value, &value);
    NSDictionary *answer = status ? nil : readProperty(object, DSDACSettingsProperty);
    if (!answer) {
        [self showStatus:[NSString stringWithFormat:@"ドライバへの反映を確認できませんでした（%d）。編集内容は残っています。もう一度「適用」を押してください。", (int)status] failed:YES];
        return;
    }
    NSDictionary *held = DSDACSanitizeSettings(answer, self.schema);
    NSArray<NSString *> *unconfirmed = DSDACApplyUnconfirmed(self.draft, self.baseline, held);
    if (unconfirmed.count) {
        [self showStatus:[NSString stringWithFormat:@"次の項目は、ドライバの値が編集内容と違います：%@。ほかの設定パネルが同時に変更した可能性があります。編集内容は残っています。もう一度「適用」を押すと、編集内容で上書きします。",
                          [self titlesOf:unconfirmed]] failed:YES];
        return;
    }
    // The driver holds every item meant here. From now on the draft starts
    // from what it holds, with the items another panel changed.
    const BOOL refreshed = ![held isEqual:self.draft];
    self.baseline = held;
    if (refreshed) {
        self.draft = [held mutableCopy];
        [self render];
    }
    // In use now; whether it is also in Core Audio's storage (and so still
    // there after a restart) the driver reports a moment later.
    NSDictionary *stats = readProperty(object, DSDACDiagnosticsProperty);
    [self confirmSaveOf:[stats[@"SettingsGeneration"] unsignedLongLongValue] refreshed:refreshed serial:self.applySerial attempt:0];
}

// Waits, without holding the window up, for storage to report on the
// settings just set: up to 3 s, asked every 100 ms.
- (void)confirmSaveOf:(uint64_t)generation refreshed:(BOOL)refreshed serial:(NSUInteger)serial attempt:(unsigned)attempt {
    if (serial != self.applySerial) return;
    NSString *reopen = @"反映するには再生アプリが出力ストリームを開き直す必要があります。";
    NSString *saved = refreshed ? [@"保存しました。変更していない項目はドライバの最新の設定を引き継ぎ、表示を更新しました。" stringByAppendingString:reopen] :
                                  [@"保存しました。" stringByAppendingString:reopen];
    const DSDACSaveResult result = DSDACSaveResultFor(readProperty(DSDACDriverObject(), DSDACDiagnosticsProperty), generation);
    switch (result) {
    case DSDACSaveUnknown:   // a driver before 0.3.30 does not report it
    case DSDACSaveDone:
        [self showStatus:saved failed:NO];
        return;
    case DSDACSaveFailed:
        [self showStatus:@"設定はドライバに反映されましたが、保存できませんでした。このままでは、Mac を再起動すると元に戻ります。もう一度「適用」を押してください。" failed:YES];
        return;
    case DSDACSavePending:
    case DSDACSaveWaitsLoad:
        break;
    }
    if (attempt >= 30) {
        if (result == DSDACSaveWaitsLoad)
            [self showStatus:[@"設定はドライバに反映されました。保存は、ドライバが保存済みの設定を読み込んだあとに行われます。" stringByAppendingString:reopen] failed:NO];
        else
            [self showStatus:@"設定はドライバに反映されましたが、保存の完了を確認できませんでした。もう一度「適用」を押してください。" failed:YES];
        return;
    }
    if (!attempt) [self showStatus:@"ドライバに反映しました。保存を確認しています…" failed:NO];
    __weak typeof(self) weak = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        [weak confirmSaveOf:generation refreshed:refreshed serial:serial attempt:attempt + 1];
    });
}

- (void)visibilityChanged:(NSNotification *)notification {
    (void)notification;
    if (self.window.occlusionState & NSWindowOcclusionStateVisible) [self refresh:nil];
}

- (void)refresh:(NSTimer *)timer {
    // Minimised, hidden or covered: nobody reads the line, so the timer does
    // not ask Core Audio for it every second (which also kept the app from
    // napping). Called without a timer, it always reads.
    if (timer && !(self.window.occlusionState & NSWindowOcclusionStateVisible)) return;
    NSDictionary *stats = readProperty(DSDACDriverObject(), DSDACDiagnosticsProperty);
    if (!stats) {
        self.diagnostics.stringValue = @"ドライバ診断　接続待ち";
        return;
    }
    double rate = [stats[@"InputRate"] doubleValue];
    if (rate && rate != self.halRate) {
        self.halRate = rate;
        [self updateEqualizerGraph];
    }
    double peak = [stats[@"Peak"] doubleValue];
    self.diagnostics.stringValue = [NSString stringWithFormat:@"%@  ·  %@ → %@ Hz  ·  ピーク %@ dBFS\n飽和候補 %@  ·  無音補填 %@  ·  破棄 %@",
        [stats[@"Running"] boolValue] ? @"再生中" : @"待機",
        stats[@"InputRate"], stats[@"OutputRate"], peak > 0 ? [NSString stringWithFormat:@"%.1f", 20*log10(peak)] : @"−∞",
        stats[@"ClipCandidates"], stats[@"SilenceFrames"], stats[@"DiscardedFrames"]];
    if (stats[@"BufferRecoveries"]) {
        self.diagnostics.stringValue = [self.diagnostics.stringValue stringByAppendingFormat:@"  ·  バッファ復帰 %@",stats[@"BufferRecoveries"]];
    }
    if (stats[@"FloorMs"]) {
        unsigned long long hal = [stats[@"HALGapFrames"] unsignedLongLongValue] + [stats[@"HALOverlapFrames"] unsignedLongLongValue];
        self.diagnostics.stringValue = [self.diagnostics.stringValue stringByAppendingFormat:
            @"\n安全余裕 %.0f ms  ·  残量 %@  ·  HAL欠落・重複 %llu  ·  USB遅延 %@  ·  USBエラー %@",
            [stats[@"FloorMs"] doubleValue],
            // Below zero: the driver could not give a value this time.
            [stats[@"LevelMs"] doubleValue] < 0 ? @"—" : [NSString stringWithFormat:@"%.0f ms", [stats[@"LevelMs"] doubleValue]],
            hal, stats[@"TransportLate"], stats[@"TransportErrors"]];
    }
    if ([stats[@"TruePeakEnabled"] boolValue]) {
        double truePeak = [stats[@"TruePeak"] doubleValue];
        NSString *level = truePeak > 0 ? [NSString stringWithFormat:@"%.1f",20*log10(truePeak)] : @"−∞";
        self.diagnostics.stringValue = [self.diagnostics.stringValue stringByAppendingFormat:@"  ·  %@ dBTP（推定）",level];
    }
}

- (void)importSettings:(id)sender {
    (void)sender;
    NSOpenPanel *dialog = NSOpenPanel.openPanel;
    dialog.allowedFileTypes = @[@"plist"];
    if ([dialog runModal] != NSModalResponseOK) return;
    NSDictionary *values = [NSDictionary dictionaryWithContentsOfURL:dialog.URL];
    NSDictionary *validated = DSDACSanitizeSettings(values, self.schema);
    NSMutableDictionary *known = [values mutableCopy];
    [known removeObjectsForKeys:[[values allKeys] filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(id key, NSDictionary *bindings) {
        (void)bindings;
        return validated[key] == nil;
    }]]];
    for (NSString *key in known) {
        if (![known[key] isEqual:validated[key]]) {
            self.status.stringValue = [NSString stringWithFormat:@"設定ファイルの値が範囲外です（%@）。", key];
            self.status.textColor = panelColor(PaletteDestructive);
            return;
        }
    }
    if (!known.count) {
        self.status.stringValue = @"設定ファイルを読み込めませんでした。";
        self.status.textColor = panelColor(PaletteDestructive);
        return;
    }
    self.draft = [settingsWithUpdatedEQDefaults(validated, self.schema) mutableCopy];
    self.baseline = nil;   // as Reset: the file replaces every item
    [self render];
    self.status.stringValue = @"設定ファイルを読み込みました。反映するには適用してください。";
    self.status.textColor = panelColor(PaletteSecondary);
}

- (void)exportSettings:(id)sender {
    (void)sender;
    if (![self collect]) return;
    NSSavePanel *dialog = NSSavePanel.savePanel;
    dialog.nameFieldStringValue = @"DS-DAC-100.plist";
    if ([dialog runModal] != NSModalResponseOK) return;
    const BOOL saved = [self.draft writeToURL:dialog.URL atomically:YES];
    self.status.stringValue = saved ? @"設定ファイルを保存しました。" : @"設定ファイルを保存できませんでした。";
    self.status.textColor = panelColor(saved ? PaletteSecondary : PaletteDestructive);
}

- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)sender {
    (void)sender;
    return YES;
}
@end

int main(void) {
    @autoreleasepool {
        NSApplication *application = NSApplication.sharedApplication;
        Panel *panel = [Panel new];
        application.delegate = panel;
        [application setActivationPolicy:NSApplicationActivationPolicyRegular];
        [application run];
    }
    return 0;
}
