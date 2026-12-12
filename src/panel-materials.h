#pragma once
#import <AppKit/AppKit.h>

// Resolution-independent front-panel materials. Textures are generated at the
// device pixel size of the current graphics context, so the panel stays sharp
// at any window size and display scale. The light comes from the top left,
// fixed to the case.

// Brushed aluminium filling `rect`. Regenerating the texture after a size change
// is deferred while the size keeps changing; `view` is redrawn when it is ready.
// `black` selects black anodised aluminium instead of the natural silver.
void PMDrawBrushedMetal(NSRect rect, NSView *view, BOOL black);

// Lathe-turned metal disc filling the oval in `disc`. `tone` brightens (+) or
// darkens (-) the metal, for faces turned away from the light.
void PMDrawSpunDisc(NSRect disc, double tone);

// Window cut into the panel with black glass behind it: chamfered edge (lit
// along the bottom, shaded along the top), dark glass and a faint reflection.
// `black` tones the edge light down for a black case.
void PMDrawGlassWindow(NSRect rect, CGFloat radius, BOOL black);

// Recessed meter window: dark bezel between `outer` and `face`, a thin lip and
// the backlit dial. `hue` (degrees), `saturation` and `lightness` (0-1) set the
// colour of the light behind the dial. Draw the scale on top, then PMDrawMeterGlass.
typedef struct { double hue, saturation, lightness; } PMLampColor;
extern const PMLampColor PMDefaultLampColor;
NSColor *PMLampColorValue(PMLampColor lamp);
void PMDrawMeterBezel(NSRect outer, NSRect face, PMLampColor lamp, BOOL black);
// Shadow of the bezel on the dial and a faint glass sheen.
void PMDrawMeterGlass(NSRect face, PMLampColor lamp);

// Bat-handle toggle in a stadium escutcheon, seen straight on. The pivot sits
// deep behind the upper end of the slot: up points the lever at the viewer, so only
// its round end shows; down tilts it so it comes out of the slot and slants
// toward the viewer. Coordinates are flipped (y grows downward).
void PMDrawToggle(NSRect hardware, BOOL up, BOOL enabled, BOOL black);
