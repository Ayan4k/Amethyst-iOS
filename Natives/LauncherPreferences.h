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

// What's New splash (shown once per version; reopenable from Settings)
void presentWhatsNew(UIViewController *presenter);
void presentWhatsNewIfNeeded(UIViewController *presenter);

NSArray* getRendererKeys(BOOL containsDefault);
NSArray* getRendererNames(BOOL containsDefault);
