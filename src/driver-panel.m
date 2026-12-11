#import <AppKit/AppKit.h>
#import <CoreText/CoreText.h>
#import "driver-settings.h"
#include <math.h>

static AudioObjectID driverObject(void) {
    CFStringRef bundle = CFSTR("local.dsdac100.driver");
    AudioObjectID object = kAudioObjectUnknown;
    AudioObjectPropertyAddress address = {kAudioHardwarePropertyTranslateBundleIDToPlugIn,
        kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    UInt32 size = sizeof object;
    AudioObjectGetPropertyData(kAudioObjectSystemObject, &address, sizeof bundle, &bundle, &size, &object);
    return object;
}

static NSDictionary *readProperty(AudioObjectID object, AudioObjectPropertySelector selector) {
    if (object == kAudioObjectUnknown) return nil;
    AudioObjectPropertyAddress address = {selector, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    CFPropertyListRef value = NULL;
    UInt32 size = sizeof value;
    if (AudioObjectGetPropertyData(object, &address, 0, NULL, &size, &value)) return nil;
    id result = CFBridgingRelease(value);
    return [result isKindOfClass:NSDictionary.class] ? result : nil;
}

static void registerPanelFonts(void) {
    NSArray<NSURL *> *fonts = [NSBundle.mainBundle URLsForResourcesWithExtension:@"ttf"
                                                                  subdirectory:@"ZenKakuGothicNew"];
    for (NSURL *font in fonts) CTFontManagerRegisterFontsForURL((__bridge CFURLRef)font, kCTFontManagerScopeProcess, NULL);
}

static NSFont *panelFont(CGFloat size, NSFontWeight weight) {
    NSString *name = weight >= NSFontWeightSemibold ? @"ZenKakuGothicNew-Bold" :
        weight >= NSFontWeightMedium ? @"ZenKakuGothicNew-Medium" : @"ZenKakuGothicNew-Regular";
    return [NSFont fontWithName:name size:size] ?: [NSFont systemFontOfSize:size weight:weight];
}

static NSTextField *textLabel(NSString *value, CGFloat size, NSFontWeight weight) {
    NSTextField *label = [NSTextField wrappingLabelWithString:value];
    label.font = panelFont(size, weight);
    return label;
}

@interface SettingsRows : NSStackView
@end

@implementation SettingsRows
- (BOOL)isFlipped { return YES; }
@end

@interface Panel : NSObject <NSApplicationDelegate, NSSearchFieldDelegate>
@property NSWindow *window;
@property NSStackView *rows;
@property NSScrollView *scroll;
@property NSSearchField *search;
@property NSTextField *heading;
@property NSTextField *summary;
@property NSButton *applyButton;
@property NSArray<NSString *> *groups;
@property NSMutableArray<NSButton *> *navigation;
@property NSString *group;
@property NSString *query;
@property NSTextField *status;
@property NSTextField *diagnostics;
@property NSArray<NSDictionary *> *schema;
@property NSMutableDictionary *draft;
@property NSMutableDictionary<NSString *, NSControl *> *controls;
@end

@implementation Panel
- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    (void)notification;
    registerPanelFonts();
    self.schema = DSDACSettingsSchema(NSBundle.mainBundle);
    self.draft = [DSDACSanitizeSettings(nil, self.schema) mutableCopy];
    self.controls = [NSMutableDictionary dictionary];
    self.groups = [[NSOrderedSet orderedSetWithArray:[self.schema valueForKey:@"group"]] array];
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

    NSStackView *sidebar = [self stackWithSpacing:3];
    sidebar.edgeInsets = NSEdgeInsetsMake(18, 14, 18, 14);
    self.search = [[NSSearchField alloc] initWithFrame:NSZeroRect];
    self.search.font = panelFont(13, NSFontWeightMedium);
    self.search.placeholderString = @"設定を検索";
    self.search.delegate = self;
    self.search.sendsSearchStringImmediately = YES;
    self.search.target = self;
    self.search.action = @selector(searchChanged:);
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
        button.font = panelFont(13, NSFontWeightMedium);
        NSMutableParagraphStyle *indent = [NSMutableParagraphStyle new];
        indent.firstLineHeadIndent = 9;
        button.attributedTitle = [[NSAttributedString alloc] initWithString:group attributes:@{
            NSFontAttributeName:button.font, NSParagraphStyleAttributeName:indent
        }];
        [sidebar addArrangedSubview:button];
        [button.widthAnchor constraintEqualToAnchor:self.search.widthAnchor].active = YES;
        [button.heightAnchor constraintEqualToConstant:28].active = YES;
        [self.navigation addObject:button];
        if ([group isEqual:@"補正FIR"] || [group isEqual:@"EQ バンド 5"] || [group isEqual:@"USB転送・復帰"])
            [sidebar setCustomSpacing:10 afterView:button];
    }
    NSScrollView *navigationScroll = [NSScrollView new];
    navigationScroll.documentView = sidebar;
    navigationScroll.hasVerticalScroller = YES;
    navigationScroll.autohidesScrollers = YES;
    navigationScroll.drawsBackground = NO;
    navigationScroll.translatesAutoresizingMaskIntoConstraints = NO;
    [sidebar.topAnchor constraintEqualToAnchor:navigationScroll.contentView.topAnchor].active = YES;
    [sidebar.leadingAnchor constraintEqualToAnchor:navigationScroll.contentView.leadingAnchor].active = YES;
    [sidebar.widthAnchor constraintEqualToConstant:208].active = YES;

    NSView *layout = [NSView new];
    layout.translatesAutoresizingMaskIntoConstraints = NO;
    NSStackView *header = [self stackWithSpacing:5];
    NSStackView *footer = [self stackWithSpacing:7];
    self.heading = textLabel(@"", 25, NSFontWeightSemibold);
    self.summary = textLabel(@"", 12, NSFontWeightMedium);
    self.summary.textColor = NSColor.secondaryLabelColor;
    [header addArrangedSubview:self.heading];
    [header addArrangedSubview:self.summary];
    self.scroll = [NSScrollView new];
    self.scroll.translatesAutoresizingMaskIntoConstraints = NO;
    self.scroll.hasVerticalScroller = YES;
    self.scroll.autohidesScrollers = YES;
    self.scroll.borderType = NSBezelBorder;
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
    self.diagnostics.textColor = NSColor.secondaryLabelColor;
    self.status = textLabel(@"", 11, NSFontWeightMedium);
    for (NSTextField *line in @[self.diagnostics, self.status]) {
        [footer addArrangedSubview:line];
        [line.widthAnchor constraintEqualToAnchor:self.scroll.widthAnchor].active = YES;
    }
    NSPopUpButton *presets = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:YES];
    presets.font = panelFont(13, NSFontWeightMedium);
    [presets addItemWithTitle:@"設定ファイルと復元"];
    NSArray *commands = @[@"開く…", @"保存…", @"ドライバから再読み込み", @"初期値に戻す"];
    SEL selectors[] = {@selector(importSettings:), @selector(exportSettings:),
                       @selector(loadDriver:), @selector(reset:)};
    for (NSUInteger i = 0; i < commands.count; ++i) {
        [presets addItemWithTitle:commands[i]];
        NSMenuItem *item = presets.lastItem;
        item.target = self;
        item.action = selectors[i];
    }
    self.applyButton = [NSButton buttonWithTitle:@"次回再生に適用" target:self action:@selector(apply:)];
    self.applyButton.font = panelFont(13, NSFontWeightSemibold);
    self.applyButton.keyEquivalent = @"\r";
    self.applyButton.keyEquivalentModifierMask = NSEventModifierFlagCommand;
    NSView *spacer = [NSView new];
    NSStackView *actions = [NSStackView stackViewWithViews:@[presets, spacer, self.applyButton]];
    actions.distribution = NSStackViewDistributionFill;
    [spacer setContentHuggingPriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];
    [footer addArrangedSubview:actions];
    [actions.widthAnchor constraintEqualToAnchor:self.scroll.widthAnchor].active = YES;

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
    NSMenu *menu = [NSMenu new];
    NSMenuItem *app = [NSMenuItem new], *edit = [NSMenuItem new];
    [menu addItem:app];
    [menu addItem:edit];
    app.submenu = [[NSMenu alloc] initWithTitle:@"DS-DAC-100"];
    [app.submenu addItemWithTitle:@"終了" action:@selector(terminate:) keyEquivalent:@"q"];
    edit.submenu = [[NSMenu alloc] initWithTitle:@"編集"];
    [edit.submenu addItemWithTitle:@"カット" action:@selector(cut:) keyEquivalent:@"x"];
    [edit.submenu addItemWithTitle:@"コピー" action:@selector(copy:) keyEquivalent:@"c"];
    [edit.submenu addItemWithTitle:@"ペースト" action:@selector(paste:) keyEquivalent:@"v"];
    [edit.submenu addItemWithTitle:@"すべてを選択" action:@selector(selectAll:) keyEquivalent:@"a"];
    NSMenuItem *find = [edit.submenu addItemWithTitle:@"設定を検索" action:@selector(focusSearch:) keyEquivalent:@"f"];
    find.target = self;
    NSApp.mainMenu = menu;
    [self loadDriver:nil];
    [self refresh:nil];
    [NSTimer scheduledTimerWithTimeInterval:1 target:self selector:@selector(refresh:) userInfo:nil repeats:YES];
    if (![self.window setFrameUsingName:@"DSDACSettingsWorkspace"]) [self.window center];
    [self.window makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];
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
    if (!self.query.length) return [item[@"group"] isEqual:self.group];
    NSString *haystack = [NSString stringWithFormat:@"%@ %@ %@ %@ %@", item[@"group"], item[@"title"],
        item[@"help"], item[@"key"] ?: @"", [item[@"labels"] componentsJoinedByString:@" "] ?: @""];
    for (NSString *term in [self.query componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceCharacterSet]) {
        if (term.length && [haystack rangeOfString:term options:NSCaseInsensitiveSearch |
            NSDiacriticInsensitiveSearch | NSWidthInsensitiveSearch].location == NSNotFound) return NO;
    }
    return YES;
}

- (void)render {
    [self.controls removeAllObjects];
    for (NSButton *button in self.navigation) {
        BOOL selected = !self.query.length && [button.title isEqual:self.group];
        button.state = selected ? NSControlStateValueOn : NSControlStateValueOff;
        button.layer.backgroundColor = selected ? [NSColor colorWithSRGBRed:.16 green:.31 blue:.46 alpha:1].CGColor : nil;
    }
    self.heading.stringValue = self.query.length ? @"検索結果" : self.group ?: @"設定";
    self.rows = [self stackWithSpacing:1];
    self.rows.edgeInsets = NSEdgeInsetsMake(4, 20, 4, 20);
    self.scroll.documentView = self.rows;
    NSClipView *clip = self.scroll.contentView;
    [NSLayoutConstraint activateConstraints:@[
        [self.rows.topAnchor constraintEqualToAnchor:clip.topAnchor],
        [self.rows.leadingAnchor constraintEqualToAnchor:clip.leadingAnchor],
        [self.rows.widthAnchor constraintEqualToAnchor:clip.widthAnchor]
    ]];
    NSUInteger shown = 0;
    for (NSDictionary *item in self.schema) {
        if (![self matches:item]) continue;
        if (shown++) {
            NSBox *divider = [NSBox new];
            divider.boxType = NSBoxSeparator;
            [self.rows addArrangedSubview:divider];
            [divider.widthAnchor constraintEqualToAnchor:self.rows.widthAnchor constant:-40].active = YES;
        }
        NSString *key = item[@"key"];
        NSControl *editor = nil;
        NSArray *labels = item[@"labels"];
        if ([labels isEqual:@[@"オフ", @"オン"]] && [item[@"values"] isEqual:@[@0, @1]]) {
            NSSwitch *toggle = [NSSwitch new];
            toggle.state = [self.draft[key] boolValue] ? NSControlStateValueOn : NSControlStateValueOff;
            editor = toggle;
        } else if (labels) {
            NSPopUpButton *choice = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
            [choice addItemsWithTitles:labels];
            NSUInteger index = [item[@"values"] indexOfObject:self.draft[key]];
            if (index != NSNotFound) [choice selectItemAtIndex:index];
            editor = choice;
        } else if (key) {
            NSTextField *field = [NSTextField textFieldWithString:[self.draft[key] description] ?: @""];
            field.placeholderString = [item[@"kind"] isEqual:@"fir"] ? @"1, 0.02, -0.01" : nil;
            field.alignment = [item[@"kind"] isEqual:@"fir"] ? NSTextAlignmentLeft : NSTextAlignmentRight;
            editor = field;
        }
        NSStackView *card = [self stackWithSpacing:5];
        card.edgeInsets = NSEdgeInsetsMake(10, 0, 10, 0);
        if (self.query.length) {
            NSTextField *category = textLabel(item[@"group"], 11, NSFontWeightMedium);
            category.textColor = NSColor.secondaryLabelColor;
            [card addArrangedSubview:category];
        }
        NSTextField *title = textLabel(item[@"title"], 15, NSFontWeightSemibold);
        NSView *space = [NSView new];
        BOOL wide = [item[@"kind"] isEqual:@"fir"];
        NSStackView *line = [NSStackView stackViewWithViews:editor && !wide ? @[title, space, editor] : @[title]];
        line.alignment = NSLayoutAttributeCenterY;
        line.distribution = NSStackViewDistributionFill;
        [card addArrangedSubview:line];
        [line.widthAnchor constraintEqualToAnchor:card.widthAnchor].active = YES;
        if (editor) {
            self.controls[key] = editor;
            editor.accessibilityLabel = item[@"title"];
            editor.toolTip = item[@"help"];
            editor.controlSize = NSControlSizeRegular;
            if (![editor isKindOfClass:NSSwitch.class]) editor.font = panelFont(13, NSFontWeightMedium);
            if (wide) {
                [card addArrangedSubview:editor];
                [editor.widthAnchor constraintEqualToAnchor:card.widthAnchor].active = YES;
            } else if ([editor isKindOfClass:NSTextField.class]) {
                [editor.widthAnchor constraintEqualToConstant:90].active = YES;
            }
        }
        NSMutableParagraphStyle *paragraph = [NSMutableParagraphStyle new];
        paragraph.lineSpacing = 3;
        paragraph.lineBreakMode = NSLineBreakByWordWrapping;
        NSTextField *description = textLabel(@"", 13, NSFontWeightRegular);
        description.attributedStringValue = [[NSAttributedString alloc] initWithString:item[@"help"] attributes:@{
            NSFontAttributeName:description.font, NSForegroundColorAttributeName:NSColor.secondaryLabelColor,
            NSParagraphStyleAttributeName:paragraph
        }];
        [card addArrangedSubview:description];
        [description.widthAnchor constraintEqualToAnchor:card.widthAnchor].active = YES;
        if (item[@"min"]) {
            NSString *range = [NSString stringWithFormat:@"範囲 %@ 〜 %@   ·   初期値 %@",
                               item[@"min"], item[@"max"], item[@"default"]];
            NSTextField *metadata = textLabel(range, 11, NSFontWeightMedium);
            metadata.textColor = NSColor.secondaryLabelColor;
            [card addArrangedSubview:metadata];
        }
        [self.rows addArrangedSubview:card];
        [card.widthAnchor constraintEqualToAnchor:self.rows.widthAnchor constant:-40].active = YES;
    }
    self.summary.stringValue = shown ? [NSString stringWithFormat:@"%lu項目", (unsigned long)shown] : @"一致する設定がありません";
    [clip scrollToPoint:NSZeroPoint];
    [self.scroll reflectScrolledClipView:clip];
}

- (BOOL)collect {
    NSMutableDictionary *updated = [self.draft mutableCopy];
    for (NSDictionary *item in self.schema) {
        NSString *key = item[@"key"];
        NSControl *editor = key ? self.controls[key] : nil;
        if (!editor) continue;
        if ([editor isKindOfClass:NSSwitch.class]) {
            updated[key] = @([(NSSwitch *)editor state] == NSControlStateValueOn ? 1 : 0);
        } else if ([editor isKindOfClass:NSPopUpButton.class]) {
            NSInteger index = [(NSPopUpButton *)editor indexOfSelectedItem];
            if (index >= 0) updated[key] = item[@"values"][index];
        } else if ([item[@"kind"] isEqual:@"fir"]) {
            updated[key] = editor.currentEditor ? editor.currentEditor.string : editor.stringValue;
        } else {
            NSScanner *scanner = [NSScanner scannerWithString:editor.currentEditor ? editor.currentEditor.string : editor.stringValue];
            double value;
            if (![scanner scanDouble:&value] || !scanner.isAtEnd || !isfinite(value)) {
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
    if ([query isEqual:self.query] || ![self collect]) return;
    self.query = query;
    self.status.stringValue = @"";
    [self render];
}

- (void)controlTextDidChange:(NSNotification *)notification {
    if (notification.object == self.search) [self searchChanged:self.search];
}

- (void)loadDriver:(id)sender {
    (void)sender;
    NSDictionary *settings = readProperty(driverObject(), DSDACSettingsProperty);
    if (settings) self.draft = [DSDACSanitizeSettings(settings, self.schema) mutableCopy];
    self.status.stringValue = settings ? @"ドライバに保存された設定を読み込みました。" :
        @"設定対応ドライバと通信できません。オフラインで編集や保存ができます。";
    [self render];
}

- (void)reset:(id)sender {
    (void)sender;
    self.draft = [DSDACSanitizeSettings(nil, self.schema) mutableCopy];
    [self render];
    self.status.stringValue = @"編集内容を初期値に戻しました。反映するには適用してください。";
}

- (void)apply:(id)sender {
    (void)sender;
    if (![self collect]) return;
    AudioObjectID object = driverObject();
    AudioObjectPropertyAddress address = {DSDACSettingsProperty, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    CFPropertyListRef value = (__bridge CFPropertyListRef)self.draft;
    OSStatus status = object ? AudioObjectSetPropertyData(object, &address, 0, NULL, sizeof value, &value) : -1;
    NSDictionary *saved = status ? nil : readProperty(object, DSDACSettingsProperty);
    self.status.stringValue = [saved isEqual:self.draft] ?
        @"保存しました。反映するには再生アプリが出力ストリームを開き直す必要があります。" :
        [NSString stringWithFormat:@"ドライバへの保存を確認できませんでした（%d）。", (int)status];
}

- (void)refresh:(NSTimer *)timer {
    (void)timer;
    NSDictionary *stats = readProperty(driverObject(), DSDACDiagnosticsProperty);
    if (!stats) {
        self.diagnostics.stringValue = @"ドライバ診断　接続待ち";
        return;
    }
    double peak = [stats[@"Peak"] doubleValue];
    self.diagnostics.stringValue = [NSString stringWithFormat:@"%@  ·  %@ → %@ Hz  ·  ピーク %@ dBFS\n飽和候補 %@  ·  無音補填 %@  ·  破棄 %@",
        [stats[@"Running"] boolValue] ? @"再生中" : @"待機",
        stats[@"InputRate"], stats[@"OutputRate"], peak > 0 ? [NSString stringWithFormat:@"%.1f", 20*log10(peak)] : @"−∞",
        stats[@"ClipCandidates"], stats[@"SilenceFrames"], stats[@"DiscardedFrames"]];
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
            return;
        }
    }
    if (!known.count) {
        self.status.stringValue = @"設定ファイルを読み込めませんでした。";
        return;
    }
    self.draft = [validated mutableCopy];
    [self render];
    self.status.stringValue = @"設定ファイルを読み込みました。反映するには適用してください。";
}

- (void)exportSettings:(id)sender {
    (void)sender;
    if (![self collect]) return;
    NSSavePanel *dialog = NSSavePanel.savePanel;
    dialog.nameFieldStringValue = @"DS-DAC-100.plist";
    if ([dialog runModal] != NSModalResponseOK) return;
    self.status.stringValue = [self.draft writeToURL:dialog.URL atomically:YES] ?
        @"設定ファイルを保存しました。" : @"設定ファイルを保存できませんでした。";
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
