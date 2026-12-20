#import "studio-views.h"

@implementation ResponseView
- (void)drawRect:(NSRect)dirtyRect {
    [super drawRect:dirtyRect];
    NSRect bounds=NSInsetRect(self.bounds,8,8);
    for (int row=0;row<3;++row) {
        [[NSColor separatorColor] setStroke];
        [NSBezierPath strokeLineFromPoint:NSMakePoint(NSMinX(bounds),NSMinY(bounds)+row*NSHeight(bounds)/2)
                                 toPoint:NSMakePoint(NSMaxX(bounds),NSMinY(bounds)+row*NSHeight(bounds)/2)];
    }
    const float *points=self.response.bytes;
    NSUInteger count=self.response.length/sizeof(float);
    if (count<2) return;
    NSBezierPath *line=[NSBezierPath bezierPath];
    [[NSColor controlAccentColor] setStroke];
    for (NSUInteger i=0;i<count;++i) {
        NSPoint p=NSMakePoint(NSMinX(bounds)+i*NSWidth(bounds)/(count-1),
                              NSMinY(bounds)+points[i]*NSHeight(bounds));
        if (!i) [line moveToPoint:p]; else [line lineToPoint:p];
    }
    [line stroke];
}
@end

@implementation ProfileForm
- (instancetype)init {
    if (!(self=[super init])) return nil;
    _phase=[[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    [_phase addItemsWithTitles:@[@"線形",@"中間",@"最小"]];
    _dither=[NSButton checkboxWithTitle:@"24ビット TPDF ディザー" target:nil action:NULL];
    _mono=[NSButton checkboxWithTitle:@"モノラル" target:nil action:NULL];
    _swap=[NSButton checkboxWithTitle:@"左右入替" target:nil action:NULL];
    _invert=[NSButton checkboxWithTitle:@"極性反転" target:nil action:NULL];
    NSArray *titles=@[@"カットオフ (% Nyquist)",@"阻止帯域の設計値 (dB)",@"フィルター長 (タップ)",
                      @"ヘッドルーム (dB)",@"EQ 中心周波数 (Hz)",@"EQ Q",@"EQ ゲイン (dB)",@"クロスフィード (%)",@"バランス (dB)"];
    NSArray *defaults=@[@"94",@"100",@"128",@"-3",@"1000",@"0.707",@"0",@"0",@"0"];
    NSArray *limits=@[@"70–99",@"40–140",@"32–256",@"−24–0",@"20–20000",@"0.1–20",@"−18–18",@"0–50",@"−12–12"];
    NSMutableArray *fields=[NSMutableArray array],*rows=[NSMutableArray array];
    [rows addObject:stack(@[label(@"フィルター位相"),_phase],NSUserInterfaceLayoutOrientationHorizontal,8)];
    for (NSUInteger i=0;i<titles.count;++i) {
        NSTextField *field=[NSTextField textFieldWithString:defaults[i]];
        [field.widthAnchor constraintEqualToConstant:66].active=YES;
        [fields addObject:field];
        [rows addObject:stack(@[label(titles[i]),field,label(limits[i])],NSUserInterfaceLayoutOrientationHorizontal,8)];
    }
    _impulseButton=button(@"補正IRを選ぶ…",self,@selector(chooseImpulse:));
    [rows addObject:stack(@[_impulseButton,button(@"解除",self,@selector(clearImpulse:))],
                          NSUserInterfaceLayoutOrientationHorizontal,5)];
    [rows addObject:_dither];
    [rows addObject:stack(@[_mono,_swap,_invert],NSUserInterfaceLayoutOrientationHorizontal,5)];
    _fields=[fields copy];
    _view=stack(rows,NSUserInterfaceLayoutOrientationVertical,6);
    return self;
}
- (void)chooseImpulse:(id)sender {
    (void)sender;
    NSOpenPanel *panel=[NSOpenPanel openPanel];
    [panel beginSheetModalForWindow:self.view.window completionHandler:^(NSModalResponse response) {
        if (response!=NSModalResponseOK) return;
        self.impulse=panel.URL;
        self.impulseButton.title=@"補正IRを変更…";
        self.impulseButton.toolTip=panel.URL.path;
    }];
}
- (void)clearImpulse:(id)sender {
    (void)sender;
    self.impulse=nil;
    self.impulseButton.title=@"補正IRを選ぶ…";
    self.impulseButton.toolTip=nil;
}
- (PCMProfile)profile {
    double values[9];
    for (unsigned i=0;i<9;++i) {
        NSScanner *scanner=[NSScanner scannerWithString:self.fields[i].stringValue];
        double value;
        if (![scanner scanDouble:&value] || !scanner.isAtEnd || !isfinite(value)) value=NAN;
        values[i]=value;
    }
    double taps=values[2];
    return (PCMProfile){values[0],values[1],values[3],values[4],values[5],values[6],values[7],values[8],
        taps>=32 && taps<=256 && floor(taps)==taps ? (unsigned)taps : 0,
        (unsigned)self.phase.indexOfSelectedItem,self.mono.state==NSControlStateValueOn,
        self.swap.state==NSControlStateValueOn,self.invert.state==NSControlStateValueOn};
}
- (NSDictionary *)preferences {
    return @{@"Fields":[self.fields valueForKey:@"stringValue"],@"Phase":@(self.phase.indexOfSelectedItem),
             @"Dither":@(self.dither.state==NSControlStateValueOn),@"Mono":@(self.mono.state),
             @"Swap":@(self.swap.state),@"Invert":@(self.invert.state),@"Impulse":self.impulse.path ?: @""};
}
- (void)restore:(NSDictionary *)preferences {
    NSArray *fields=preferences[@"Fields"];
    if (![fields isKindOfClass:[NSArray class]] || fields.count!=self.fields.count) return;
    for (NSUInteger i=0;i<fields.count;++i)
        if ([fields[i] isKindOfClass:[NSString class]]) self.fields[i].stringValue=fields[i];
    NSInteger phase=[preferences[@"Phase"] integerValue];
    if (phase>=0 && phase<self.phase.numberOfItems) [self.phase selectItemAtIndex:phase];
    self.dither.state=[preferences[@"Dither"] boolValue];
    self.mono.state=[preferences[@"Mono"] boolValue];
    self.swap.state=[preferences[@"Swap"] boolValue];
    self.invert.state=[preferences[@"Invert"] boolValue];
    NSString *path=preferences[@"Impulse"];
    if ([path isKindOfClass:[NSString class]] && path.length) {
        self.impulse=[NSURL fileURLWithPath:path];
        self.impulseButton.title=@"補正IRを変更…";
        self.impulseButton.toolTip=path;
    }
}
@end

@implementation PlayerWindow
- (BOOL)canBecomeKeyWindow { return YES; }
- (BOOL)canBecomeMainWindow { return YES; }
@end
