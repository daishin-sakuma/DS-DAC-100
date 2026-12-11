#import <AppKit/AppKit.h>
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

static NSTextField *textLabel(NSString *value, CGFloat size, NSFontWeight weight) {
    NSTextField *label = [NSTextField wrappingLabelWithString:value];
    label.font = [NSFont systemFontOfSize:size weight:weight];
    return label;
}

@interface SettingsRows : NSStackView
@end

@implementation SettingsRows
- (BOOL)isFlipped { return YES; }
@end

@interface Panel : NSObject <NSApplicationDelegate>
@property NSWindow *window;
@property NSStackView *rows;
@property NSScrollView *scroll;
@property NSPopUpButton *section;
@property NSTextField *status;
@property NSTextField *diagnostics;
@property NSArray<NSDictionary *> *schema;
@property NSMutableDictionary *draft;
@property NSMutableDictionary<NSString *, NSControl *> *controls;
@end

@implementation Panel
- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    (void)notification;
    self.schema = DSDACSettingsSchema(NSBundle.mainBundle);
    self.draft = [DSDACSanitizeSettings(nil, self.schema) mutableCopy];
    self.controls = [NSMutableDictionary dictionary];
    self.window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 820, 710)
        styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable |
                  NSWindowStyleMaskResizable backing:NSBackingStoreBuffered defer:NO];
    self.window.title = @"DS-DAC-100設定パネル";
    self.window.minSize = NSMakeSize(670, 540);
    NSView *content = self.window.contentView;
    NSStackView *layout = [NSStackView new];
    layout.orientation = NSUserInterfaceLayoutOrientationVertical;
    layout.alignment = NSLayoutAttributeLeading;
    layout.spacing = 12;
    layout.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:layout];
    [NSLayoutConstraint activateConstraints:@[
        [layout.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:24],
        [layout.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-24],
        [layout.topAnchor constraintEqualToAnchor:content.topAnchor constant:22],
        [layout.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-18]
    ]];
    [layout addArrangedSubview:textLabel(@"DS-DAC-100", 29, NSFontWeightSemibold)];
    NSTextField *subtitle = textLabel(@"システム出力のPCM補正、変換、USB転送を調整します。適用した設定は次にオーディオストリームを開くときに反映されます。", 13, NSFontWeightRegular);
    subtitle.textColor = NSColor.secondaryLabelColor;
    [layout addArrangedSubview:subtitle];
    [subtitle.widthAnchor constraintEqualToAnchor:layout.widthAnchor].active = YES;
    self.diagnostics = textLabel(@"", 12, NSFontWeightMedium);
    [layout addArrangedSubview:self.diagnostics];
    [self.diagnostics.widthAnchor constraintEqualToAnchor:layout.widthAnchor].active = YES;
    self.section = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    for (NSDictionary *item in self.schema) {
        NSString *group = item[@"group"];
        if (group && ![self.section itemWithTitle:group]) [self.section addItemWithTitle:group];
    }
    self.section.target = self;
    self.section.action = @selector(changeSection:);
    [layout addArrangedSubview:self.section];
    self.scroll = [NSScrollView new];
    self.scroll.hasVerticalScroller = YES;
    self.scroll.autohidesScrollers = YES;
    self.scroll.borderType = NSBezelBorder;
    self.scroll.translatesAutoresizingMaskIntoConstraints = NO;
    [layout addArrangedSubview:self.scroll];
    [self.scroll.widthAnchor constraintEqualToAnchor:layout.widthAnchor].active = YES;
    [self.scroll setContentHuggingPriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationVertical];
    self.status = textLabel(@"", 12, NSFontWeightMedium);
    [layout addArrangedSubview:self.status];
    [self.status.widthAnchor constraintEqualToAnchor:layout.widthAnchor].active = YES;
    NSButton *apply = [NSButton buttonWithTitle:@"次回再生に適用" target:self action:@selector(apply:)];
    NSStackView *actions = [NSStackView stackViewWithViews:@[
        [NSButton buttonWithTitle:@"ドライバから読み込む" target:self action:@selector(loadDriver:)],
        [NSButton buttonWithTitle:@"初期値に戻す" target:self action:@selector(reset:)],
        [NSButton buttonWithTitle:@"開く…" target:self action:@selector(importSettings:)],
        [NSButton buttonWithTitle:@"保存…" target:self action:@selector(exportSettings:)],
        apply
    ]];
    [layout addArrangedSubview:actions];
    [self loadDriver:nil];
    [self refresh:nil];
    [NSTimer scheduledTimerWithTimeInterval:1 target:self selector:@selector(refresh:) userInfo:nil repeats:YES];
    [self.window center];
    [self.window makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];
}

- (void)render {
    [self.controls removeAllObjects];
    self.rows = [SettingsRows new];
    self.rows.orientation = NSUserInterfaceLayoutOrientationVertical;
    self.rows.alignment = NSLayoutAttributeLeading;
    self.rows.spacing = 8;
    self.rows.edgeInsets = NSEdgeInsetsMake(16, 19, 16, 19);
    self.rows.translatesAutoresizingMaskIntoConstraints = NO;
    self.scroll.documentView = self.rows;
    NSClipView *clip = self.scroll.contentView;
    [NSLayoutConstraint activateConstraints:@[
        [self.rows.topAnchor constraintEqualToAnchor:clip.topAnchor],
        [self.rows.leadingAnchor constraintEqualToAnchor:clip.leadingAnchor],
        [self.rows.widthAnchor constraintEqualToAnchor:clip.widthAnchor]
    ]];
    for (NSDictionary *item in self.schema) {
        if (![item[@"group"] isEqual:self.section.titleOfSelectedItem]) continue;
        NSString *key = item[@"key"];
        NSControl *editor = nil;
        if (item[@"values"]) {
            NSPopUpButton *choice = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
            [choice addItemsWithTitles:item[@"labels"]];
            NSUInteger index = [item[@"values"] indexOfObject:self.draft[key]];
            if (index != NSNotFound) [choice selectItemAtIndex:index];
            editor = choice;
        } else if (key) {
            NSTextField *field = [NSTextField textFieldWithString:[self.draft[key] description] ?: @""];
            field.accessibilityLabel = item[@"title"];
            field.placeholderString = [item[@"kind"] isEqual:@"fir"] ? @"例  1, 0.02, -0.01" : nil;
            editor = field;
        }
        NSTextField *title = textLabel(item[@"title"], 14, NSFontWeightSemibold);
        [self.rows addArrangedSubview:title];
        if (editor) {
            self.controls[key] = editor;
            [self.rows addArrangedSubview:editor];
            if ([editor isKindOfClass:NSTextField.class]) {
                CGFloat width = [item[@"kind"] isEqual:@"fir"] ? 435 : 115;
                [editor.widthAnchor constraintEqualToConstant:width].active = YES;
            }
        }
        NSString *help = item[@"help"];
        if (item[@"min"]) {
            help = [help stringByAppendingFormat:@"\n設定範囲 %@ 〜 %@　｜　初期値 %@",
                item[@"min"], item[@"max"], item[@"default"]];
        }
        NSTextField *description = textLabel(help, 12, NSFontWeightRegular);
        description.textColor = NSColor.secondaryLabelColor;
        [self.rows addArrangedSubview:description];
        [description.widthAnchor constraintEqualToAnchor:self.rows.widthAnchor constant:-38].active = YES;
        [self.rows setCustomSpacing:20 afterView:description];
    }
    [clip scrollToPoint:NSZeroPoint];
    [self.scroll reflectScrolledClipView:clip];
}

- (BOOL)collect {
    [self.window makeFirstResponder:nil];
    NSMutableDictionary *updated = [self.draft mutableCopy];
    for (NSDictionary *item in self.schema) {
        NSString *key = item[@"key"];
        NSControl *editor = key ? self.controls[key] : nil;
        if (!editor) continue;
        if ([editor isKindOfClass:NSPopUpButton.class]) {
            NSInteger index = [(NSPopUpButton *)editor indexOfSelectedItem];
            if (index >= 0) updated[key] = item[@"values"][index];
        } else if ([item[@"kind"] isEqual:@"fir"]) {
            updated[key] = editor.stringValue;
        } else {
            NSScanner *scanner = [NSScanner scannerWithString:editor.stringValue];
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

- (void)changeSection:(NSPopUpButton *)sender {
    NSString *requested = sender.titleOfSelectedItem;
    if ([self collect]) {
        self.status.stringValue = @"";
        [self render];
    } else {
        for (NSDictionary *item in self.schema) {
            NSString *key = item[@"key"];
            if (key && self.controls[key]) {
                [sender selectItemWithTitle:item[@"group"]];
                return;
            }
        }
        [sender selectItemWithTitle:requested];
    }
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
    self.diagnostics.stringValue = [NSString stringWithFormat:@"%@　%@ → %@ Hz　｜　ピーク %@ dBFS　｜　飽和候補 %@　｜　無音補填 %@　｜　破棄 %@",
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
