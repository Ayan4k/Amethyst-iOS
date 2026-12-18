#import <UIKit/UIKit.h>

void loadPreferences(BOOL reset);
void toggleIsolatedPref(BOOL forceEnable);

id getPrefObject(NSString *key);
BOOL getPrefBool(NSString *key);
float getPrefFloat(NSString *key);
NSInteger getPrefInt(NSString *key);

void setPrefObject(NSString *key, id value);
void setPrefBool(NSString *key, BOOL value);
void setPrefFloat(NSString *key, float value);
void setPrefInt(NSString *key, NSInteger value);

void resetWarnings();

BOOL getEntitlementValue(NSString *key);

UIEdgeInsets getDefaultSafeArea();
CGRect getSafeArea(CGRect screenBounds);
void setSafeArea(CGSize screenSize, CGRect safeArea);

NSString* getSelectedJavaHome(NSString* defaultJRETag, int minVersion);

// Custom background / accent colour (Settings > General)
extern NSString *const LauncherThemeDidChangeNotification;
UIColor *getCustomAccentColor(void); // nil when the default Amethyst purple is used
UIColor *getAccentColor(void);       // custom colour, or the default purple
NSString *getCustomBackgroundPath(void);
BOOL hasCustomBackground(void);
UIImage *getCustomBackgroundImage(void); // nil when unset/unreadable
void applyCustomTheme(void); // window tint + notify observers (split view, Play capsule)
void applyCustomBackgroundToViewTree(UIView *root); // clear/restore table & page backgrounds
BOOL isChristmasThemeEnabled(void); // Settings > General toggle, default on

// Ready-made theme packs (Settings > General): one tap sets the accent
// colour and the background gradient together. A manual custom colour or
// custom background image still wins over the pack. The Christmas pack
// also turns the Christmas snow toggle on (and the other packs turn it
// off) at apply time only; after that the snow toggle is manual again.
NSString *getThemePack(void); // @"", @"Amethyst Purple", @"Midnight", @"Christmas"
void applyThemePack(NSString *pack);
NSArray<UIColor *> *getThemeGradientColors(BOOL darkAppearance); // nil: no pack
BOOL hasThemedBackground(void); // custom image, pack gradient, or star layer

// Appearance (Settings > General): @"Auto" follows the system, or the
// user forces @"Light" / @"Dark". Applied live by applyCustomTheme().
NSString *getAppearanceSetting(void);

// Calm animated star layer behind the menu (Settings > General, default
// on, subtle). Paused in the background, in game, and by battery saver.
BOOL isAnimatedBackgroundEnabled(void);

// Liquid Glass capsules take a subtle tint from the accent / custom
// background (Settings > General, default on). The Play capsule keeps
// its established accent tint either way; the toggle controls the
// profile-selector capsule (and the background-derived part of Play).
BOOL isTintedGlassEnabled(void);
UIColor *getGlassTintColor(CGFloat alpha); // nil when tinted glass is off
UIColor *getPlayGlassTintColor(void);

// Battery saver (Settings > General, default on): at <=20% battery
// (unplugged) or in Low Power Mode, snow and the star layer pause until
// the battery recovers. Turning the toggle off is a manual override.
BOOL isBatterySaverEnabled(void);
BOOL isBatterySaverActive(void);

// What's New splash (shown once per version; reopenable from Settings)
void presentWhatsNew(UIViewController *presenter);
void presentWhatsNewIfNeeded(UIViewController *presenter);

NSArray* getRendererKeys(BOOL containsDefault);
NSArray* getRendererNames(BOOL containsDefault);
