// The installer app, for people who do not build the driver themselves.
//
// It carries a compiled driver without KORG's firmware (Resources/DSDAC.driver)
// and scripts/kit.sh. Given KORG's installer image, which each user downloads
// from KORG, it takes the firmware out of it, puts it in a copy of the driver,
// signs that copy ad hoc, makes the macOS installer package and opens it. All of
// it with the tools every Mac has; nothing is downloaded and nothing is sent.
#import <Cocoa/Cocoa.h>

static BOOL japanese(void) {
    static BOOL value;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ value = [NSLocale.preferredLanguages.firstObject hasPrefix:@"ja"]; });
    return value;
}
#define L(ja, en) (japanese() ? (ja) : (en))

static NSString *const KORGImage = @"AudioGate4_and_USBAudioDevice_Setup_r4.dmg";

// What kit.sh said on its last run, kept for a report when it failed:
// ~/Library/Logs/DS-DAC-100 Installer.log (this run's only). nil when it
// could not be written.
static NSString *keepLog(NSString *text, int status) {
    NSURL *logs = [[NSFileManager.defaultManager URLsForDirectory:NSLibraryDirectory inDomains:NSUserDomainMask].firstObject
                   URLByAppendingPathComponent:@"Logs" isDirectory:YES];
    NSURL *file = [logs URLByAppendingPathComponent:@"DS-DAC-100 Installer.log"];
    NSDictionary *info = NSBundle.mainBundle.infoDictionary;
    NSString *head = [NSString stringWithFormat:@"%@\nDS-DAC-100 Installer %@ (%@), macOS %@\nkit.sh installer: exit status %d\n\n",
                      [NSDate date], info[@"CFBundleShortVersionString"], info[@"CFBundleVersion"],
                      NSProcessInfo.processInfo.operatingSystemVersionString, status];
    [NSFileManager.defaultManager createDirectoryAtURL:logs withIntermediateDirectories:YES attributes:nil error:NULL];
    return [[head stringByAppendingString:text] writeToURL:file atomically:YES encoding:NSUTF8StringEncoding error:NULL] ? file.path : nil;
}

// Where KORG's image is dropped: the whole area takes one file.
@interface DropView : NSView
@property (copy) void (^dropped)(NSURL *url);
@property (nonatomic) BOOL highlighted;
@property (nonatomic) BOOL enabled;
@end

@implementation DropView
- (instancetype)initWithFrame:(NSRect)frame {
    if ((self = [super initWithFrame:frame])) {
        _enabled = YES;
        [self registerForDraggedTypes:@[NSPasteboardTypeFileURL]];
    }
    return self;
}
- (void)setHighlighted:(BOOL)highlighted { _highlighted = highlighted; self.needsDisplay = YES; }
- (void)drawRect:(NSRect)dirty {
    (void)dirty;
    NSBezierPath *path = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(self.bounds, 2, 2) xRadius:10 yRadius:10];
    [[(self.highlighted ? NSColor.controlAccentColor : NSColor.quaternaryLabelColor) colorWithAlphaComponent:self.highlighted ? 0.18 : 0.35] setFill];
    [path fill];
    CGFloat dash[] = {6, 4};
    [path setLineDash:dash count:2 phase:0];
    path.lineWidth = 1.5;
    [(self.highlighted ? NSColor.controlAccentColor : NSColor.tertiaryLabelColor) setStroke];
    [path stroke];
}
- (NSURL *)fileIn:(id<NSDraggingInfo>)info {
    NSArray<NSURL *> *urls = [info.draggingPasteboard readObjectsForClasses:@[NSURL.class]
                                                                    options:@{NSPasteboardURLReadingFileURLsOnlyKey: @YES}];
    return urls.count == 1 ? urls.firstObject : nil;
}
- (NSDragOperation)draggingEntered:(id<NSDraggingInfo>)info {
    if (!self.enabled || ![self fileIn:info]) return NSDragOperationNone;
    self.highlighted = YES;
    return NSDragOperationCopy;
}
- (void)draggingExited:(id<NSDraggingInfo>)info { (void)info; self.highlighted = NO; }
- (BOOL)performDragOperation:(id<NSDraggingInfo>)info {
    NSURL *url = self.enabled ? [self fileIn:info] : nil;
    self.highlighted = NO;
    if (!url) return NO;
    // After the drag has ended: the source (Finder) waits for this to return.
    void (^dropped)(NSURL *) = self.dropped;
    dispatch_async(dispatch_get_main_queue(), ^{ if (dropped) dropped(url); });
    return YES;
}
@end

@interface Installer : NSObject <NSApplicationDelegate>
@end

@implementation Installer {
    NSWindow *window_;
    DropView *drop_;
    NSTextField *dropLabel_;
    NSButton *choose_;
    NSProgressIndicator *progress_;
    NSTextField *status_;
    NSString *work_;   // the last run's folder, with the package it made
    NSURL *pending_;   // a file the app was opened with, until the window is there
    BOOL busy_;
}

- (NSTextField *)label:(NSString *)text size:(CGFloat)size weight:(NSFontWeight)weight {
    NSTextField *label = [NSTextField wrappingLabelWithString:text];
    label.font = [NSFont systemFontOfSize:size weight:weight];
    label.selectable = NO;
    label.translatesAutoresizingMaskIntoConstraints = NO;
    return label;
}

- (NSButton *)button:(NSString *)title action:(SEL)action {
    NSButton *button = [NSButton buttonWithTitle:title target:self action:action];
    button.translatesAutoresizingMaskIntoConstraints = NO;
    return button;
}

- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    (void)notification;
    [self installMenu];
    NSString *version = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"";
    window_ = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 580, 560)
                                          styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable
                                            backing:NSBackingStoreBuffered defer:NO];
    window_.title = [NSString stringWithFormat:L(@"DS-DAC-100 ドライバのインストール（%@）", @"Install the DS-DAC-100 driver (%@)"), version];

    NSTextField *heading = [self label:L(@"KORG DS-DAC-100 用 macOS ドライバ（非公式）", @"macOS driver for the KORG DS-DAC-100 (unofficial)") size:17 weight:NSFontWeightSemibold];
    NSTextField *intro = [self label:L(@"DS-DAC-100 を動かすには、KORG のファームウェアが必要です。このアプリには入っていません。KORG が配っている公式インストーラから、この Mac の中で取り出します。",
                                       @"The DS-DAC-100 needs KORG's firmware, which this app does not contain. The app takes it out of KORG's official installer, here on this Mac.")
                                size:13 weight:NSFontWeightRegular];
    intro.textColor = NSColor.secondaryLabelColor;
    NSTextField *step1 = [self label:[NSString stringWithFormat:L(@"1.  KORG のページから「AudioGate 4 と USB オーディオデバイスのセットアップ」（macOS 用）をダウンロードします。ファイル名は %@ です。開かずに、そのままにしてください。",
                                                                  @"1.  Download “AudioGate 4 and USB Audio Device Setup” for macOS from KORG's page. The file is named %@. Leave it as it is; do not open it."), KORGImage]
                                size:13 weight:NSFontWeightRegular];
    NSButton *page = [self button:L(@"KORG のダウンロードページを開く", @"Open KORG's download page") action:@selector(openKORG:)];
    NSTextField *step2 = [self label:L(@"2.  ダウンロードしたファイルを、下の枠にドラッグします。", @"2.  Drag the downloaded file into the box below.") size:13 weight:NSFontWeightRegular];

    drop_ = [[DropView alloc] initWithFrame:NSZeroRect];
    drop_.translatesAutoresizingMaskIntoConstraints = NO;
    __weak typeof(self) weak = self;
    drop_.dropped = ^(NSURL *url) { [weak start:url]; };
    dropLabel_ = [self label:[NSString stringWithFormat:L(@"ここに %@ をドロップ", @"Drop %@ here"), KORGImage] size:13 weight:NSFontWeightMedium];
    dropLabel_.alignment = NSTextAlignmentCenter;
    dropLabel_.textColor = NSColor.secondaryLabelColor;
    choose_ = [self button:L(@"ファイルを選ぶ…", @"Choose the file…") action:@selector(choose:)];
    [drop_ addSubview:dropLabel_];
    [drop_ addSubview:choose_];

    NSTextField *step3 = [self label:L(@"3.  macOS のインストーラが開きます。案内に従ってインストールし、終わったら Mac を再起動します。",
                                       @"3.  The macOS installer opens. Follow it, then restart your Mac.") size:13 weight:NSFontWeightRegular];
    progress_ = [[NSProgressIndicator alloc] initWithFrame:NSZeroRect];
    progress_.style = NSProgressIndicatorStyleSpinning;
    progress_.controlSize = NSControlSizeSmall;
    progress_.displayedWhenStopped = NO;
    progress_.translatesAutoresizingMaskIntoConstraints = NO;
    status_ = [self label:@"" size:13 weight:NSFontWeightRegular];
    status_.selectable = YES;
    NSTextField *note = [self label:L(@"このアプリは株式会社コルグとは関係がなく、同社の承認や支援を受けていません。作られるインストーラには KORG のファームウェアが入るので、ほかの人に渡さないでください。",
                                      @"This app is not affiliated with, endorsed by or supported by KORG Inc. The installer it makes contains KORG's firmware: do not pass it on.")
                               size:11 weight:NSFontWeightRegular];
    note.textColor = NSColor.tertiaryLabelColor;

    NSView *content = window_.contentView;
    for (NSView *view in @[heading, intro, step1, page, step2, drop_, step3, progress_, status_, note]) [content addSubview:view];
    NSDictionary *views = NSDictionaryOfVariableBindings(heading, intro, step1, page, step2, drop_, step3, progress_, status_, note, dropLabel_, choose_);
    for (NSString *name in @[@"heading", @"intro", @"step1", @"step2", @"drop_", @"step3", @"note"])
        [content addConstraints:[NSLayoutConstraint constraintsWithVisualFormat:[NSString stringWithFormat:@"H:|-24-[%@]-24-|", name] options:0 metrics:nil views:views]];
    [content addConstraints:[NSLayoutConstraint constraintsWithVisualFormat:@"H:|-44-[page]" options:0 metrics:nil views:views]];
    [content addConstraints:[NSLayoutConstraint constraintsWithVisualFormat:@"H:|-24-[progress_]-8-[status_]-24-|" options:0 metrics:nil views:views]];
    [content addConstraints:[NSLayoutConstraint constraintsWithVisualFormat:
        @"V:|-20-[heading]-8-[intro]-18-[step1]-8-[page]-16-[step2]-10-[drop_(120)]-16-[step3]-14-[status_(>=52)]-(>=12)-[note]-16-|" options:0 metrics:nil views:views]];
    [progress_.topAnchor constraintEqualToAnchor:status_.topAnchor constant:1].active = YES;
    [progress_.widthAnchor constraintEqualToConstant:16].active = YES;
    [drop_ addConstraints:[NSLayoutConstraint constraintsWithVisualFormat:@"H:|-16-[dropLabel_]-16-|" options:0 metrics:nil views:views]];
    [drop_ addConstraints:[NSLayoutConstraint constraintsWithVisualFormat:@"V:|-28-[dropLabel_]-12-[choose_]" options:0 metrics:nil views:views]];
    [choose_.centerXAnchor constraintEqualToAnchor:drop_.centerXAnchor].active = YES;

    [window_ center];
    [window_ makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];

    if (pending_) [self start:pending_];
    pending_ = nil;
}

// KORG's image dropped on the app's icon, or `open -a "DS-DAC-100 Installer" <image>`.
// At launch this comes before the window is there.
- (void)application:(NSApplication *)application openURLs:(NSArray<NSURL *> *)urls {
    (void)application;
    if (urls.count != 1 || !urls.firstObject.isFileURL) return;
    if (window_) [self start:urls.firstObject]; else pending_ = urls.firstObject;
}

- (void)installMenu {
    NSMenu *bar = [NSMenu new];
    NSMenuItem *app = [bar addItemWithTitle:@"" action:NULL keyEquivalent:@""];
    app.submenu = [[NSMenu alloc] initWithTitle:@"DS-DAC-100"];
    NSMenuItem *about = [app.submenu addItemWithTitle:L(@"このアプリについて", @"About This App") action:@selector(showAbout:) keyEquivalent:@""];
    about.target = self;
    [app.submenu addItem:NSMenuItem.separatorItem];
    [app.submenu addItemWithTitle:L(@"終了", @"Quit") action:@selector(terminate:) keyEquivalent:@"q"];
    NSMenuItem *edit = [bar addItemWithTitle:@"" action:NULL keyEquivalent:@""];
    edit.submenu = [[NSMenu alloc] initWithTitle:L(@"編集", @"Edit")];
    [edit.submenu addItemWithTitle:L(@"コピー", @"Copy") action:@selector(copy:) keyEquivalent:@"c"];
    [edit.submenu addItemWithTitle:L(@"すべてを選択", @"Select All") action:@selector(selectAll:) keyEquivalent:@"a"];
    NSApp.mainMenu = bar;
}

// The About window, with the licences of this app and of the driver it installs
// (Licenses.txt, put together by the Makefile).
- (void)showAbout:(id)sender {
    (void)sender;
    NSURL *url = [NSBundle.mainBundle URLForResource:@"Licenses" withExtension:@"txt"];
    NSString *text = url ? [NSString stringWithContentsOfURL:url encoding:NSUTF8StringEncoding error:NULL] : nil;
    NSDictionary *attributes = @{NSFontAttributeName: [NSFont monospacedSystemFontOfSize:10 weight:NSFontWeightRegular],
                                 NSForegroundColorAttributeName: NSColor.labelColor};
    [NSApp orderFrontStandardAboutPanelWithOptions:@{NSAboutPanelOptionCredits: [[NSAttributedString alloc] initWithString:text ?: @"" attributes:attributes]}];
}

- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)sender { (void)sender; return YES; }

- (void)openKORG:(id)sender {
    (void)sender;
    [NSWorkspace.sharedWorkspace openURL:[NSURL URLWithString:L(@"https://www.korg.com/jp/support/download/product/0/276/",
                                                                @"https://www.korg.com/us/support/download/product/0/276/")]];
}

- (void)choose:(id)sender {
    (void)sender;
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.allowedFileTypes = @[@"dmg"];
    panel.message = [NSString stringWithFormat:L(@"KORG からダウンロードした %@ を選んでください。", @"Choose the %@ you downloaded from KORG."), KORGImage];
    panel.directoryURL = [NSFileManager.defaultManager URLsForDirectory:NSDownloadsDirectory inDomains:NSUserDomainMask].firstObject;
    [panel beginSheetModalForWindow:window_ completionHandler:^(NSModalResponse response) {
        if (response == NSModalResponseOK && panel.URL) [self start:panel.URL];
    }];
}

- (void)show:(NSString *)text colour:(NSColor *)colour busy:(BOOL)busy {
    busy_ = busy;
    status_.stringValue = text;
    status_.textColor = colour;
    drop_.enabled = !busy;
    choose_.enabled = !busy;
    if (busy) [progress_ startAnimation:nil]; else [progress_ stopAnimation:nil];
}

- (void)start:(NSURL *)image {
    if (busy_) return;
    [self show:L(@"インストーラを作っています…（1分ほどかかります）", @"Making the installer… (about a minute)") colour:NSColor.labelColor busy:YES];
    NSString *kit = [NSBundle.mainBundle pathForResource:@"kit" ofType:@"sh"];
    NSString *driver = [NSBundle.mainBundle.resourcePath stringByAppendingPathComponent:@"DSDAC.driver"];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSFileManager *files = NSFileManager.defaultManager;
        NSString *failure = nil, *package = nil, *note = nil;
        int status = 1;
        // A folder of this run's own. KORG's image is copied into it first, by this
        // app, which the drop or the file dialog has given the file to: the tools
        // that open the image are other programs and might not be let into the
        // folder it lies in (Downloads, Desktop and Documents are protected).
        NSString *template = [NSTemporaryDirectory() stringByAppendingPathComponent:@"DS-DAC-100-Installer.XXXXXX"];
        char *path = strdup(template.fileSystemRepresentation);
        NSString *work = mkdtemp(path) ? [files stringWithFileSystemRepresentation:path length:strlen(path)] : nil;
        free(path);
        NSError *error = nil;
        NSString *copy = [work stringByAppendingPathComponent:@"KORG.dmg"];
        if (!kit || ![files fileExistsAtPath:driver])
            failure = L(@"このアプリの中身が足りません。ダウンロードし直してください。", @"Parts of this app are missing. Please download it again.");
        else if (!work)
            failure = L(@"作業用のフォルダを作れませんでした。", @"The working folder could not be made.");
        else if (![files copyItemAtPath:image.path toPath:copy error:&error])
            failure = [NSString stringWithFormat:L(@"ファイルを読めませんでした：%@", @"The file could not be read: %@"), error.localizedDescription];
        else {
            package = [work stringByAppendingPathComponent:@"DS-DAC-100.pkg"];
            NSTask *task = [NSTask new];
            task.executableURL = [NSURL fileURLWithPath:@"/bin/bash"];
            task.arguments = @[kit, @"installer", copy, driver, package];
            task.standardInput = NSFileHandle.fileHandleWithNullDevice;
            task.standardOutput = NSFileHandle.fileHandleWithNullDevice;
            NSPipe *errors = [NSPipe pipe];
            task.standardError = errors;
            if (![task launchAndReturnError:&error])
                failure = error.localizedDescription;
            else {
                NSData *data = [errors.fileHandleForReading readDataToEndOfFile];
                [task waitUntilExit];
                status = task.terminationReason == NSTaskTerminationReasonExit ? task.terminationStatus : -1;
                NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] ?: @"";
                if (status == 10)
                    failure = L(@"このファイルはディスクイメージとして開けませんでした。ダウンロードが途中で止まっていないか確かめて、もう一度ダウンロードしてください。",
                                @"This file could not be opened as a disk image. Check that the download finished, or download it again.");
                else if (status == 11)
                    failure = [NSString stringWithFormat:L(@"このファイルには、必要なファームウェアが入っていません。KORG のページにある macOS 用の %@ を使ってください（ほかの版や、Windows 用のファイルは使えません）。",
                                                           @"This file does not hold the firmware the driver needs. Use %@ for macOS from KORG's page (other versions and the Windows files will not do)."), KORGImage];
                else if (status != 0) {
                    // Something this app cannot put right by itself: what
                    // happened is kept in a log, and the message says what
                    // to try and where the log is.
                    NSString *log = keepLog(text, status);
                    NSString *where = log ? [log stringByAbbreviatingWithTildeInPath] : L(@"（保存できませんでした）", @"(could not be saved)");
                    failure = [NSString stringWithFormat:status == 12 ?
                        L(@"ファームウェアは取り出せましたが、インストーラのパッケージを作れませんでした（%d）。もう一度ファイルをドラッグして試してください。直らないときは、ログ（%@）を添えて GitHub の Issue で知らせてください。インストール手順の「自分でビルドする方法」でもインストールできます。",
                          @"The firmware was taken out, but the installer package could not be made (%d). Drag the file in again to retry. If it keeps failing, please open an issue on GitHub with the log (%@). The install guide's “Building it yourself” is another way to install.") :
                        L(@"インストーラを作れませんでした（%d）。もう一度ファイルをドラッグして試してください。直らないときは、ログ（%@）を添えて GitHub の Issue で知らせてください。",
                          @"The installer could not be made (%d). Drag the file in again to retry. If it keeps failing, please open an issue on GitHub with the log (%@)."),
                        status, where];
                } else if ([text containsString:@"could not be ejected"]) {
                    note = L(@"\nKORG のディスクイメージを取り出せませんでした。Mac を再起動すると外れます。",
                             @"\nKORG's disk image could not be ejected. It goes away when the Mac restarts.");
                }
            }
            [files removeItemAtPath:copy error:NULL];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (failure) {
                if (work) [files removeItemAtPath:work error:NULL];
                [self show:failure colour:NSColor.systemRedColor busy:NO];
                return;
            }
            // An earlier run's package goes; this one stays while the macOS installer
            // has it open, and the system clears it with its temporary files. It holds
            // KORG's firmware and is made anew each time.
            if (self->work_) [files removeItemAtPath:self->work_ error:NULL];
            self->work_ = work;
            BOOL opened = [NSWorkspace.sharedWorkspace openURL:[NSURL fileURLWithPath:package]];
            [self show:opened ? [L(@"macOS のインストーラを開きました。案内に従ってインストールし、終わったら Mac を再起動してください。再起動のあと、DS-DAC-100 をつなぐと、サウンドの出力に出てきます。",
                                   @"The macOS installer is open. Follow it, then restart your Mac. After the restart, connect the DS-DAC-100: it appears among the sound outputs.")
                                 stringByAppendingString:note ?: @""]
                              : L(@"インストーラはできましたが、開けませんでした。もう一度ファイルをドラッグして試してください。", @"The installer was made but could not be opened. Drag the file in again to retry.")
                colour:opened ? NSColor.labelColor : NSColor.systemRedColor busy:NO];
        });
    });
}
@end

int main(void) {
    @autoreleasepool {
        NSApplication *app = NSApplication.sharedApplication;
        app.activationPolicy = NSApplicationActivationPolicyRegular;
        Installer *delegate = [Installer new];
        app.delegate = delegate;
        [app run];
    }
    return 0;
}
