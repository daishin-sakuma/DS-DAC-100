#pragma once
// The settings panel's look: its fonts, the zinc palette shared by the
// workspace and its controls, and the Heroicons it draws.
#import <AppKit/AppKit.h>

// Semantic zinc palette (sRGB, 0xRRGGBB).
enum {
    PaletteBackground=0x09090b, PaletteSurface=0x111113, PaletteMuted=0x252528, PaletteBorder=0x3f3f46,
    PaletteForeground=0xf4f4f5, PaletteSecondary=0xa1a1aa, PaletteDestructive=0xfca5a5,
    // The equalizer's curves: L to L (and the selected band), R to R.
    PaletteLeftCurve=0x7dd3fc, PaletteRightCurve=0xfbbf83
};
NSColor *panelColor(unsigned rgb);
// Noto Sans JP from the app bundle, for this process.
void registerPanelFonts(void);
NSFont *panelFont(CGFloat size, NSFontWeight weight);
// A layer-backed fill, corner radius and (when `outline` is not 0) a 1-pt border.
void panelSurfaceStyle(NSView *view, unsigned fill, CGFloat radius, unsigned outline);
// A Heroicon from the app bundle as a template image; nil when it is missing.
NSImage *panelHeroIcon(NSString *name, CGFloat size);
