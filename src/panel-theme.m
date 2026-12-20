#import "panel-theme.h"
#import <CoreText/CoreText.h>

void registerPanelFonts(void) {
    NSURL *font = [NSBundle.mainBundle URLForResource:@"NotoSansJP" withExtension:@"ttf" subdirectory:@"NotoSansJP"];
    if (font) CTFontManagerRegisterFontsForURL((__bridge CFURLRef)font, kCTFontManagerScopeProcess, NULL);
}

NSFont *panelFont(CGFloat size, NSFontWeight weight) {
    NSString *name = weight >= NSFontWeightSemibold ? @"NotoSansJP-Thin_SemiBold" :
        weight >= NSFontWeightMedium ? @"NotoSansJP-Thin_Medium" : @"NotoSansJP-Thin_Regular";
    return [NSFont fontWithName:name size:size] ?: [NSFont systemFontOfSize:size weight:weight];
}

NSColor *panelColor(unsigned rgb) {
    return [NSColor colorWithSRGBRed:((rgb >> 16) & 255)/255.0
                               green:((rgb >> 8) & 255)/255.0 blue:(rgb & 255)/255.0 alpha:1];
}

void panelSurfaceStyle(NSView *view, unsigned fill, CGFloat radius, unsigned outline) {
    view.wantsLayer = YES;
    view.layer.backgroundColor = panelColor(fill).CGColor;
    view.layer.cornerRadius = radius;
    view.layer.borderWidth = outline ? 1 : 0;
    view.layer.borderColor = outline ? panelColor(outline).CGColor : NULL;
}

NSImage *panelHeroIcon(NSString *name, CGFloat size) {
    NSURL *url = [NSBundle.mainBundle URLForResource:name withExtension:@"pdf" subdirectory:@"Heroicons"];
    NSImage *icon = url ? [[NSImage alloc] initWithContentsOfURL:url] : nil;
    icon.size = NSMakeSize(size, size);
    icon.template = YES;
    return icon;
}
