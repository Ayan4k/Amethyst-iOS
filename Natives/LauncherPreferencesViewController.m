#import <Foundation/Foundation.h>
#import <PhotosUI/PhotosUI.h>

#import "DBNumberedSlider.h"
#import "HostManagerBridge.h"
#import "LauncherNavigationController.h"
#import "LauncherMenuViewController.h"
#import "LauncherPreferences.h"
#import "LauncherPreferencesViewController.h"
#import "LauncherPrefContCfgViewController.h"
#import "LauncherPrefMouseCursorViewController.h"
#import "LauncherWorldsHistory.h"
#import "LauncherPrefManageJREViewController.h"
#import "PLBackupManager.h"
#import "UIKit+hook.h"

#import "config.h"
#import "ios_uikit_bridge.h"
#import "utils.h"
#import "installer/modpack/CurseForgeAPI.h"

@interface AMWallpaperLibraryViewController : UICollectionViewController <UICollectionViewDelegateFlowLayout>
@end

@interface LauncherPreferencesViewController()<PHPickerViewControllerDelegate, UIColorPickerViewControllerDelegate>
@property(nonatomic) NSArray<NSString*> *rendererKeys, *rendererList;
- (void)openWallpaperLibrary;
- (void)showPerformancePresets;
- (void)showKeyboardShortcuts;
@end

@implementation LauncherPreferencesViewController

- (id)init {
    self = [super init];
    self.title = localize(@"Settings", nil);
    return self;
}

- (NSString *)imageName {
    return @"gearshape";
}

- (void)viewDidLoad
{
    if (self.customizationOnly) {
        self.title = localize(@"preference.section.customization", nil);
    }
    self.getPreference = ^id(NSString *section, NSString *key){
        NSString *keyFull = [NSString stringWithFormat:@"%@.%@", section, key];
        return getPrefObject(keyFull);
    };
    self.setPreference = ^(NSString *section, NSString *key, id value){
        NSString *keyFull = [NSString stringWithFormat:@"%@.%@", section, key];
        setPrefObject(keyFull, value);
    };
    
    self.hasDetail = YES;
    self.prefSearchEnabled = YES;
    self.prefDetailVisible = self.navigationController == nil;
    
    self.prefSections = @[@"general", @"customization", @"video", @"control", @"java", @"debug"];

    self.rendererKeys = getRendererKeys(NO);
    self.rendererList = getRendererNames(NO);
    
    BOOL(^whenNotInGame)() = ^BOOL(){
        return self.navigationController != nil;
    };
    self.prefContents = @[
        @[
            // General settings
            @{@"icon": @"cube"},
            @{@"key": @"curseforge_api_key", @"icon": @"key", @"type": self.typeButton,
              @"enableCondition": whenNotInGame, @"action": ^void(){ [self editCurseForgeKey]; }},
            @{@"key": @"check_sha",
              @"hasDetail": @YES,
              @"icon": @"lock.shield",
              @"type": self.typeSwitch,
              @"enableCondition": whenNotInGame
            },
            @{@"key": @"cosmetica",
              @"hasDetail": @YES,
              @"icon": @"eyeglasses",
              @"type": self.typeSwitch,
              @"enableCondition": whenNotInGame
            },
            @{@"key": @"playtime",
              @"hasDetail": @YES,
              @"icon": @"clock",
              @"type": self.typeSwitch,
              @"enableCondition": whenNotInGame
            },
            @{@"key": @"backup_export",
              @"hasDetail": @YES,
              @"icon": @"archivebox",
              @"type": self.typeButton,
              @"enableCondition": whenNotInGame,
              @"action": ^void(){
                  [PLBackupManager exportBackupFromViewController:self sourceView:self.view];
              }
            },
            @{@"key": @"backup_import",
              @"hasDetail": @YES,
              @"icon": @"square.and.arrow.down",
              @"type": self.typeButton,
              @"enableCondition": whenNotInGame,
              @"action": ^void(){
                  [PLBackupManager importFromViewController:self completion:^{
                      [self.tableView reloadData];
                  }];
              }
            },
            @{@"key": @"world_backup_reminder",
              @"hasDetail": @YES,
              @"icon": @"bell.badge",
              @"type": self.typeSwitch,
              @"enableCondition": whenNotInGame
            },
            @{@"key": @"world_backup_now",
              @"hasDetail": @YES,
              @"icon": @"externaldrive.badge.timemachine",
              @"type": self.typeButton,
              @"enableCondition": whenNotInGame,
              @"action": ^void(){
                  [PLBackupManager backupWorldsNowFromViewController:self];
              }
            },
            @{@"key": @"prelaunch_check",
              @"hasDetail": @YES,
              @"icon": @"checklist",
              @"type": self.typeSwitch,
              @"enableCondition": whenNotInGame
            },
            @{@"key": @"debug_logging",
              @"hasDetail": @YES,
              @"icon": @"doc.badge.gearshape",
              @"type": self.typeSwitch,
              @"action": ^(BOOL enabled){
                  debugLogEnabled = enabled;
                  NSLog(@"[Debugging] Debug log enabled: %@", enabled ? @"YES" : @"NO");
              }
            },
            @{@"key": @"whats_new",
              @"hasDetail": @YES,
              @"icon": @"sparkles",
              @"type": self.typeButton,
              @"enableCondition": whenNotInGame,
              @"action": ^void(){ presentWhatsNew(self); }
            },
            @{@"key": @"storage_warning",
              @"hasDetail": @YES,
              @"icon": @"internaldrive",
              @"type": self.typeSwitch,
              @"enableCondition": whenNotInGame
            },
            @{@"key": @"storage_usage",
              @"hasDetail": @YES,
              @"icon": @"chart.bar",
              @"type": self.typeButton,
              @"enableCondition": whenNotInGame,
              @"action": ^void(){ [AMEWorldsHistory presentStorageUsageFromViewController:self]; }
            },
            @{@"key": @"crash_history",
              @"hasDetail": @YES,
              @"icon": @"exclamationmark.triangle",
              @"type": self.typeButton,
              @"enableCondition": whenNotInGame,
              @"action": ^void(){ [AMEWorldsHistory presentCrashHistoryFromViewController:self]; }
            },
            @{@"key": @"reset_warnings",
              @"icon": @"exclamationmark.triangle",
              @"type": self.typeButton,
              @"enableCondition": whenNotInGame,
              @"action": ^void(){
                  resetWarnings();
              }
            },
            @{@"key": @"reset_settings",
              @"icon": @"trash",
              @"type": self.typeButton,
              @"enableCondition": whenNotInGame,
              @"requestReload": @YES,
              @"showConfirmPrompt": @YES,
              @"destructive": @YES,
              @"action": ^void(){
                  loadPreferences(YES);
                  [self.tableView reloadData];
              }
            },
            @{@"key": @"erase_demo_data",
              @"icon": @"trash",
              @"type": self.typeButton,
              @"enableCondition": ^BOOL(){
                  NSString *demoPath = [NSString stringWithFormat:@"%s/.demo", getenv("AME_HOME")];
                  int count = [NSFileManager.defaultManager contentsOfDirectoryAtPath:demoPath error:nil].count;
                  return whenNotInGame() && count > 0;
              },
              @"showConfirmPrompt": @YES,
              @"destructive": @YES,
              @"action": ^void(){
                  NSString *demoPath = [NSString stringWithFormat:@"%s/.demo", getenv("AME_HOME")];
                  NSError *error;
                  if([NSFileManager.defaultManager removeItemAtPath:demoPath error:&error]) {
                      [NSFileManager.defaultManager createDirectoryAtPath:demoPath
                                              withIntermediateDirectories:YES attributes:nil error:nil];
                      [NSFileManager.defaultManager changeCurrentDirectoryPath:demoPath];
                      if (getenv("DEMO_LOCK")) {
                          [(LauncherNavigationController *)self.navigationController fetchLocalVersionList];
                      }
                  } else {
                      NSLog(@"Error in erase_demo_data: %@", error);
                      showDialog(localize(@"Error", nil), error.localizedDescription);
                  }
              }
            }
        ], @[
            // Customization (Mohamed, 2026-12-20): every appearance
            // option that used to crowd General Settings lives here now.
            // Items keep prefSection general so their stored keys
            // (general.appicon, general.christmas_theme, ...) do not
            // change and nobody loses their current setup.
            @{@"icon": @"paintpalette"},
            @{@"prefSection": @"general", @"key": @"appicon",
              @"hasDetail": @YES,
              @"icon": @"paintbrush",
              @"type": self.typePickField,
              @"enableCondition": ^BOOL(){
                  return UIApplication.sharedApplication.supportsAlternateIcons;
              },
              @"action": ^void(NSString *iconName) {
                  if ([iconName isEqualToString:@"AppIcon-Light"]) {
                      iconName = nil;
                  }
                  [UIApplication.sharedApplication setAlternateIconName:iconName completionHandler:^(NSError * _Nullable error) {
                      if (error == nil) return;
                      NSLog(@"Error in appicon: %@", error);
                      showDialog(localize(@"Error", nil), error.localizedDescription);
                  }];
              },
              @"pickKeys": @[
                  @"AppIcon-Light",
                  @"AppIcon-Dark",
                  @"AppIcon-Amethyst",
                  @"AppIcon-Midnight",
                  @"AppIcon-Christmas",
                  @"AppIcon-Prism",
                  @"AppIcon-PrismDark",
                  @"AppIcon-PrismClearLight",
                  @"AppIcon-PrismClearDark",
                  @"AppIcon-Minecraft",
                  @"AppIcon-Development",
              ],
              @"pickList": @[
                  localize(@"preference.title.appicon-default", nil),
                  localize(@"preference.title.appicon-dark", nil),
                  localize(@"preference.title.appicon-amethyst", nil),
                  localize(@"preference.title.appicon-midnight", nil),
                  localize(@"preference.title.appicon-christmas", nil),
                  localize(@"preference.title.appicon-prism", nil),
                  localize(@"preference.title.appicon-prism-dark", nil),
                  localize(@"preference.title.appicon-prism-clear-light", nil),
                  localize(@"preference.title.appicon-prism-clear-dark", nil),
                  localize(@"preference.title.appicon-minecraft", nil),
                  localize(@"preference.title.appicon-development", nil)
              ],
              @"pickImages": @[
                  @"AppIcon-Light60x60@2x",
                  @"AppIcon-Dark60x60@2x",
                  @"AppIcon-Amethyst60x60@2x",
                  @"AppIcon-Midnight60x60@2x",
                  @"AppIcon-Christmas60x60@2x",
                  @"AppIcon-Prism60x60@2x",
                  @"AppIcon-PrismDark60x60@2x",
                  @"AppIcon-PrismClearLight60x60@2x",
                  @"AppIcon-PrismClearDark60x60@2x",
                  @"AppIcon-Minecraft60x60@2x",
                  @"AppIcon-Development60x60@2x",
              ]
            },
            @{@"prefSection": @"general", @"key": @"theme_pack",
              @"hasDetail": @YES,
              @"icon": @"paintbrush.pointed",
              @"type": self.typePickField,
              @"enableCondition": whenNotInGame,
              @"action": ^void(NSString *pack) {
                  applyThemePack(pack);
                  [self.tableView reloadData]; // Christmas switch follows
              },
              @"pickKeys": @[@"None", @"Amethyst Purple", @"Midnight", @"Christmas"],
              @"pickList": @[
                  localize(@"preference.title.theme_pack-none", nil),
                  localize(@"preference.title.theme_pack-amethyst", nil),
                  localize(@"preference.title.theme_pack-midnight", nil),
                  localize(@"preference.title.theme_pack-christmas", nil)
              ]
            },
            @{@"prefSection": @"general", @"key": @"appearance",
              @"hasDetail": @YES,
              @"icon": @"circle.lefthalf.filled",
              @"type": self.typePickField,
              @"enableCondition": whenNotInGame,
              @"action": ^void(NSString *appearance) {
                  applyCustomTheme(); // applies live, Auto follows system
              },
              @"pickKeys": @[@"Auto", @"Light", @"Dark"],
              @"pickList": @[
                  localize(@"preference.title.appearance-auto", nil),
                  localize(@"preference.title.appearance-light", nil),
                  localize(@"preference.title.appearance-dark", nil)
              ]
            },
            @{@"prefSection": @"general", @"key": @"custom_background",
              @"hasDetail": @YES,
              @"icon": @"photo.on.rectangle.angled",
              @"type": self.typeButton,
              @"enableCondition": whenNotInGame,
              @"action": ^void(){ [self editCustomBackground]; }
            },
            @{@"prefSection": @"general", @"key": @"wallpaper_library",
              @"hasDetail": @YES,
              @"icon": @"photo.stack",
              @"type": self.typeButton,
              @"enableCondition": whenNotInGame,
              @"action": ^void(){ [self openWallpaperLibrary]; }
            },
            @{@"prefSection": @"general", @"key": @"background_blur",
              @"hasDetail": @YES,
              @"icon": @"drop.halffull",
              @"type": self.typeSwitch,
              @"enableCondition": whenNotInGame,
              @"action": ^(BOOL enabled){
                  applyCustomTheme(); // blur overlay updates live
              }
            },
            @{@"prefSection": @"general", @"key": @"custom_color",
              @"hasDetail": @YES,
              @"icon": @"paintpalette",
              @"type": self.typeButton,
              @"enableCondition": whenNotInGame,
              @"action": ^void(){ [self editCustomColor]; }
            },
            @{@"prefSection": @"general", @"key": @"christmas_theme",
              @"hasDetail": @YES,
              @"icon": @"snowflake",
              @"type": self.typeSwitch,
              @"enableCondition": whenNotInGame,
              @"action": ^(BOOL enabled){
                  applyCustomTheme(); // snow + accent update live
              }
            },
            @{@"prefSection": @"general", @"key": @"animated_background",
              @"hasDetail": @YES,
              @"icon": @"wand.and.stars",
              @"type": self.typeSwitch,
              @"enableCondition": whenNotInGame,
              @"action": ^(BOOL enabled){
                  applyCustomTheme(); // star layer updates live
              }
            },
            @{@"prefSection": @"general", @"key": @"tinted_glass",
              @"hasDetail": @YES,
              @"icon": @"eyedropper.halffull",
              @"type": self.typeSwitch,
              @"enableCondition": whenNotInGame,
              @"action": ^(BOOL enabled){
                  applyCustomTheme(); // glass capsules update live
              }
            },
            @{@"prefSection": @"general", @"key": @"battery_saver",
              @"hasDetail": @YES,
              @"icon": @"leaf",
              @"type": self.typeSwitch,
              @"enableCondition": whenNotInGame,
              @"action": ^(BOOL enabled){
                  applyCustomTheme(); // pause/resume effects immediately
              }
            },
            @{@"prefSection": @"general", @"key": @"intro_animation",
              @"hasDetail": @YES,
              @"icon": @"play.circle",
              @"type": self.typeSwitch,
              @"enableCondition": whenNotInGame
            },
            @{@"prefSection": @"general", @"key": @"ui_sounds",
              @"hasDetail": @YES,
              @"icon": @"speaker.wave.2",
              @"type": self.typeSwitch,
              @"enableCondition": whenNotInGame,
              @"action": ^(BOOL enabled){
                  if (enabled) playUISuccessSound();
              }
            },
            @{@"prefSection": @"general", @"key": @"haptics",
              @"hasDetail": @YES,
              @"icon": @"hand.tap",
              @"type": self.typeSwitch,
              @"enableCondition": whenNotInGame,
              @"action": ^(BOOL enabled){
                  if (enabled) playUISuccessHaptic();
              }
            },
            @{@"prefSection": @"general", @"key": @"news_card",
              @"hasDetail": @YES,
              @"icon": @"newspaper",
              @"type": self.typeSwitch,
              @"enableCondition": whenNotInGame,
              @"action": ^(BOOL enabled){
                  applyCustomTheme(); // main-menu news card shows/hides live
              }
            },
            @{@"prefSection": @"general", @"key": @"hidden_sidebar",
              @"hasDetail": @YES,
              @"icon": @"sidebar.leading",
              @"type": self.typeSwitch,
              @"enableCondition": whenNotInGame
            },
        ], @[
            // Video and renderer settings
            @{@"icon": @"video"},
            @{@"key": @"renderer",
              @"hasDetail": @YES,
              @"icon": @"cpu",
              @"type": self.typePickField,
              @"enableCondition": whenNotInGame,
              @"pickKeys": self.rendererKeys,
              @"pickList": self.rendererList
            },
            @{@"key": @"performance_preset",
              @"hasDetail": @YES,
              @"icon": @"gauge.with.needle",
              @"type": self.typeButton,
              @"suppressDoneAlert": @YES,
              @"enableCondition": whenNotInGame,
              @"action": ^void(){ [self showPerformancePresets]; }
            },
            @{@"key": @"resolution",
              @"hasDetail": @YES,
              @"icon": @"viewfinder",
              @"type": self.typeSlider,
              @"min": @(25),
              @"max": @(150)
            },
            @{@"key": @"max_framerate",
              @"hasDetail": @YES,
              @"icon": @"timelapse",
              @"type": self.typeSwitch,
              @"enableCondition": ^BOOL(){
                  return whenNotInGame() && (UIScreen.mainScreen.maximumFramesPerSecond > 60);
              }
            },
            @{@"key": @"dynamic_resolution",
              @"hasDetail": @YES,
              @"icon": @"arrow.up.left.and.arrow.down.right",
              @"type": self.typeSwitch,
              @"enableCondition": whenNotInGame
            },
            @{@"key": @"dynamic_resolution_target",
              @"hasDetail": @YES,
              @"icon": @"gauge",
              @"type": self.typeSlider,
              @"min": @(30),
              @"max": @(120)
            },
            @{@"key": @"vsync",
              @"hasDetail": @YES,
              @"icon": @"rectangle.on.rectangle",
              @"type": self.typeSwitch,
              @"enableCondition": whenNotInGame
            },
            @{@"key": @"frame_pacing",
              @"hasDetail": @YES,
              @"icon": @"metronome",
              @"type": self.typePickField,
              @"enableCondition": whenNotInGame,
              @"pickKeys": @[@"stable", @"low_latency"],
              @"pickList": @[@"Stable (FIFO)", @"Low latency (mailbox-style)"]
            },
            @{@"key": @"zink_descriptors_lazy",
              @"hasDetail": @YES,
              @"icon": @"flask",
              @"type": self.typeSwitch,
              @"enableCondition": whenNotInGame
            },
            @{@"key": @"mvk_sync_submits_off",
              @"hasDetail": @YES,
              @"icon": @"flask",
              @"type": self.typeSwitch,
              @"enableCondition": whenNotInGame
            },
            @{@"key": @"performance_hud",
              @"hasDetail": @YES,
              @"icon": @"waveform.path.ecg",
              @"type": self.typeSwitch,
              @"enableCondition": ^BOOL(){
                  return [CAMetalLayer instancesRespondToSelector:@selector(developerHUDProperties)];
              }
            },
            @{@"key": @"mobilegl_fast_shader_load",
              @"hasDetail": @YES,
              @"icon": @"hare",
              @"type": self.typeSwitch,
              @"enableCondition": whenNotInGame
            },
            @{@"key": @"mobilegl_buffer_compat",
              @"hasDetail": @YES,
              @"icon": @"square.stack.3d.up",
              @"type": self.typeSwitch,
              @"enableCondition": whenNotInGame
            },
            @{@"key": @"mobilegl_relaxed",
              @"hasDetail": @YES,
              @"icon": @"slider.horizontal.3",
              @"type": self.typeSwitch,
              @"enableCondition": whenNotInGame
            },
            @{@"key": @"moltenvk_fast_math",
              @"hasDetail": @YES,
              @"icon": @"bolt",
              @"type": self.typeSwitch,
              @"enableCondition": whenNotInGame
            },
            @{@"key": @"moltenvk_argument_buffers",
              @"hasDetail": @YES,
              @"icon": @"square.grid.3x3",
              @"type": self.typeSwitch,
              @"enableCondition": whenNotInGame
            },
            @{@"key": @"moltenvk_smooth_scaling",
              @"hasDetail": @YES,
              @"icon": @"arrow.up.left.and.arrow.down.right",
              @"type": self.typeSwitch,
              @"enableCondition": whenNotInGame
            },
            @{@"key": @"fullscreen_airplay",
              @"hasDetail": @YES,
              @"icon": @"airplayvideo",
              @"type": self.typeSwitch,
              @"action": ^(BOOL enabled){
                  if (self.navigationController != nil) return;
                  if (UIApplication.sharedApplication.connectedScenes.count < 2) return;
                  if (enabled) {
                      [self.presentingViewController performSelector:@selector(switchToExternalDisplay)];
                  } else {
                      [self.presentingViewController performSelector:@selector(switchToInternalDisplay)];
                  }
              }
            },
            @{@"key": @"silence_other_audio",
              @"hasDetail": @YES,
              @"icon": @"speaker.slash",
              @"type": self.typeSwitch
            },
            @{@"key": @"silence_with_switch",
              @"hasDetail": @YES,
              @"icon": @"speaker.zzz",
              @"type": self.typeSwitch
            },
            @{@"key": @"allow_microphone",
              @"hasDetail": @YES,
              @"icon": @"mic",
              @"type": self.typeSwitch
            },
        ], @[
            // Control settings
            @{@"icon": @"gamecontroller"},
            @{@"key": @"default_gamepad_ctrl",
                @"icon": @"hammer",
                @"type": self.typeChildPane,
                @"enableCondition": whenNotInGame,
                @"canDismissWithSwipe": @NO,
                @"class": LauncherPrefContCfgViewController.class
            },
            @{@"key": @"controller_navigation",
                @"icon": @"gamecontroller",
                @"hasDetail": @YES,
                @"type": self.typeSwitch,
                @"enableCondition": whenNotInGame,
            },
            @{@"key": @"keyboard_shortcuts",
                @"icon": @"keyboard",
                @"hasDetail": @YES,
                @"type": self.typeButton,
                @"suppressDoneAlert": @YES,
                @"enableCondition": whenNotInGame,
                @"action": ^void(){ [self showKeyboardShortcuts]; }
            },
            @{@"key": @"hardware_hide",
                @"icon": @"eye.slash",
                @"hasDetail": @YES,
                @"type": self.typeSwitch,
            },
            @{@"key": @"recording_hide",
                @"icon": @"eye.slash",
                @"hasDetail": @YES,
                @"type": self.typeSwitch,
            },
            @{@"key": @"touch_input_mode",
              @"hasDetail": @YES,
              @"icon": @"hand.point.up.left",
              @"type": self.typePickField,
              @"pickKeys": @[@"auto", @"original"],
              @"pickList": @[localize(@"preference.touch_input_mode.auto", nil),
                             localize(@"preference.touch_input_mode.original", nil)],
              @"enableCondition": whenNotInGame
            },
            @{@"key": @"touch_shortcuts",
              @"hasDetail": @YES,
              @"icon": @"rectangle.and.hand.point.up.left",
              @"type": self.typeSwitch,
            },
            @{@"key": @"gesture_mouse",
                @"icon": @"cursorarrow.click",
                @"hasDetail": @YES,
                @"type": self.typeSwitch,
            },
            @{@"key": @"gesture_hotbar",
                @"icon": @"hand.tap",
                @"hasDetail": @YES,
                @"type": self.typeSwitch,
            },
            @{@"key": @"disable_haptics",
                @"icon": @"wave.3.left",
                @"hasDetail": @NO,
                @"type": self.typeSwitch,
            },
            @{@"key": @"slideable_hotbar",
                @"hasDetail": @YES,
                @"icon": @"slider.horizontal.below.rectangle",
                @"type": self.typeSwitch
            },
            @{@"key": @"press_duration",
                @"hasDetail": @YES,
                @"icon": @"cursorarrow.click.badge.clock",
                @"type": self.typeSlider,
                @"min": @(100),
                @"max": @(1000),
            },
            @{@"key": @"button_scale",
                @"hasDetail": @YES,
                @"icon": @"aspectratio",
                @"type": self.typeSlider,
                @"min": @(50), // 80?
                @"max": @(500)
            },
            @{@"key": @"mouse_scale",
                @"hasDetail": @YES,
                @"icon": @"arrow.up.left.and.arrow.down.right.circle",
                @"type": self.typeSlider,
                @"min": @(25),
                @"max": @(300)
            },
            @{@"key": @"mouse_speed",
                @"hasDetail": @YES,
                @"icon": @"cursorarrow.motionlines",
                @"type": self.typeSlider,
                @"min": @(25),
                @"max": @(300)
            },
            @{@"key": @"virtmouse_enable",
                @"hasDetail": @YES,
                @"icon": @"cursorarrow.rays",
                @"type": self.typeSwitch
            },
            @{@"key": @"mouse_cursor",
                @"hasDetail": @YES,
                @"icon": @"cursorarrow",
                @"type": self.typeChildPane,
                @"canDismissWithSwipe": @YES,
                @"class": LauncherPrefMouseCursorViewController.class
            },
            @{@"key": @"gyroscope_enable",
                @"hasDetail": @YES,
                @"icon": @"gyroscope",
                @"type": self.typeSwitch,
                @"enableCondition": ^BOOL(){
                    return realUIIdiom != UIUserInterfaceIdiomTV;
                }
            },
            @{@"key": @"gyroscope_invert_x_axis",
                @"hasDetail": @YES,
                @"icon": @"arrow.left.and.right",
                @"type": self.typeSwitch,
                @"enableCondition": ^BOOL(){
                    return realUIIdiom != UIUserInterfaceIdiomTV;
                }
            },
            @{@"key": @"gyroscope_sensitivity",
                @"hasDetail": @YES,
                @"icon": @"move.3d",
                @"type": self.typeSlider,
                @"min": @(50),
                @"max": @(300),
                @"enableCondition": ^BOOL(){
                    return realUIIdiom != UIUserInterfaceIdiomTV;
                }
            }
        ], @[
        // Java tweaks
            @{@"icon": @"sparkles"},
            @{@"key": @"manage_runtime",
                @"hasDetail": @YES,
                @"icon": @"cube",
                @"type": self.typeChildPane,
                @"canDismissWithSwipe": @YES,
                @"class": LauncherPrefManageJREViewController.class,
                @"enableCondition": whenNotInGame
            },
            @{@"key": @"java_args",
                @"hasDetail": @YES,
                @"icon": @"slider.vertical.3",
                @"type": self.typeTextField,
                @"enableCondition": whenNotInGame
            },
            @{@"key": @"env_variables",
                @"hasDetail": @YES,
                @"icon": @"terminal",
                @"type": self.typeTextField,
                @"enableCondition": whenNotInGame
            },
            @{@"key": @"auto_ram",
                @"hasDetail": @YES,
                @"icon": @"slider.horizontal.3",
                @"type": self.typeSwitch,
                @"enableCondition": whenNotInGame,
                @"warnCondition": ^BOOL(){
                    return !isJailbroken;
                },
                @"warnKey": @"auto_ram_warn",
                @"requestReload": @YES
            },
            @{@"key": @"allocated_memory",
                @"hasDetail": @YES,
                @"icon": @"memorychip",
                @"type": self.typeSlider,
                @"min": @(250),
                @"max": @((NSProcessInfo.processInfo.physicalMemory / 1048576) * 0.85),
                @"enableCondition": ^BOOL(){
                    return !getPrefBool(@"java.auto_ram") && whenNotInGame();
                },
                @"warnCondition": ^BOOL(DBNumberedSlider *view){
                    return view.value >= NSProcessInfo.processInfo.physicalMemory / 1048576 * 0.37;
                },
                @"warnKey": @"mem_warn"
            }
        ], @[
            // Debug settings - only recommended for developer use
            @{@"icon": @"ladybug"},
            @{@"key": @"debug_always_attached_jit",
                @"hasDetail": @YES,
                @"icon": @"app.connected.to.app.below.fill",
                @"type": self.typeSwitch,
                @"enableCondition": ^BOOL(){
                    return DeviceHasJITFlags(JIT_FLAG_FORCE_MIRRORED | JIT_FLAG_HAS_TXM) && whenNotInGame();
                },
            },
            @{@"key": @"debug_skip_wait_jit",
                @"hasDetail": @YES,
                @"icon": @"forward",
                @"type": self.typeSwitch,
                @"enableCondition": whenNotInGame
            },
            @{@"key": @"debug_hide_home_indicator",
                @"hasDetail": @YES,
                @"icon": @"iphone.and.arrow.forward",
                @"type": self.typeSwitch,
                @"enableCondition": ^BOOL(){
                    return
                        self.splitViewController.view.safeAreaInsets.bottom > 0 ||
                        self.view.safeAreaInsets.bottom > 0;
                }
            },
            @{@"key": @"debug_ipad_ui",
                @"hasDetail": @YES,
                @"icon": @"ipad",
                @"type": self.typeSwitch,
                @"enableCondition": whenNotInGame
            },
            @{@"key": @"debug_auto_correction",
                @"hasDetail": @YES,
                @"icon": @"textformat.abc.dottedunderline",
                @"type": self.typeSwitch
            }
        ]
    ];

    // Customization lives in the sidebar, above Share Log, not as a
    // section inside Settings (Mohamed, 2026-12-20). The appearance
    // rows above stay defined once, at index 1; the sidebar instance
    // shows only them, Settings shows everything else. Stored keys are
    // untouched either way (the rows keep prefSection general).
    if (self.customizationOnly) {
        self.prefSectionsVisible = YES;
        self.prefSections = @[@"customization"];
        self.prefContents = @[self.prefContents[1]];
    } else {
        NSMutableArray<NSString *> *sections = self.prefSections.mutableCopy;
        [sections removeObject:@"customization"];
        self.prefSections = sections;
        NSMutableArray *contents = self.prefContents.mutableCopy;
        [contents removeObjectAtIndex:1];
        self.prefContents = contents;
    }

    [super viewDidLoad];
    if (self.navigationController == nil) {
        self.tableView.alpha = 0.9;
    }
    if (NSProcessInfo.processInfo.isMacCatalystApp) {
        UIButton *closeButton = [UIButton buttonWithType:UIButtonTypeClose];
        closeButton.frame = CGRectOffset(closeButton.frame, 10, 10);
        [closeButton addTarget:self action:@selector(actionClose) forControlEvents:UIControlEventTouchUpInside];
        [self.view addSubview:closeButton];
    }
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    if (self.navigationController == nil) {
        [self.presentingViewController performSelector:@selector(updatePreferenceChanges)];
    }
}

- (void)actionClose {
    [self dismissViewControllerAnimated:YES completion:nil];
}

#pragma mark UITableView

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (self.prefIsSearching) {
        return nil;
    }
    section = [self prefOriginalSectionForDisplaySection:section];
    if (section == 0 && !self.customizationOnly) { // Add to general section
        return [NSString stringWithFormat:@"Angel Aura Amethyst %@-%s (%s/%s)\n%@ on %@ (%s)\nPID: %d",
            NSBundle.mainBundle.infoDictionary[@"CFBundleShortVersionString"],
            CONFIG_TYPE, CONFIG_BRANCH, CONFIG_COMMIT,
            UIDevice.currentDevice.completeOSVersion, [HostManager GetModelName], getenv("AME_DETECTEDINST"), getpid()];
    }

    NSString *footer = NSLocalizedStringWithDefaultValue(([NSString stringWithFormat:@"preference.section.footer.%@", self.prefSections[section]]), @"Localizable", NSBundle.mainBundle, @" ", nil);
    if ([footer isEqualToString:@" "]) {
        return nil;
    }
    return footer;
}



#pragma mark Performance presets / keyboard shortcuts

// Presets only set preference keys that already exist (PLPreferences
// defaults / the rows in this screen). The renderer is deliberately
// untouched: the right renderer depends on the Minecraft version.
- (NSDictionary<NSString *, NSDictionary<NSString *, id> *> *)performancePresets {
    return @{
        @"fps": @{
            @"video.resolution": @75, @"video.max_framerate": @YES,
            @"video.dynamic_resolution": @YES,
            @"video.dynamic_resolution_target": @120,
            @"video.vsync": @NO, @"video.frame_pacing": @"low_latency",
            @"video.moltenvk_fast_math": @YES,
            @"video.moltenvk_argument_buffers": @YES,
        },
        @"quality": @{
            @"video.resolution": @100, @"video.max_framerate": @YES,
            @"video.dynamic_resolution": @NO,
            @"video.vsync": @YES, @"video.frame_pacing": @"stable",
            @"video.moltenvk_fast_math": @YES,
            @"video.moltenvk_argument_buffers": @YES,
            @"video.moltenvk_smooth_scaling": @YES,
        },
        @"battery": @{
            @"video.resolution": @50, @"video.max_framerate": @NO,
            @"video.dynamic_resolution": @YES,
            @"video.dynamic_resolution_target": @30,
            @"video.vsync": @YES, @"video.frame_pacing": @"stable",
            @"general.battery_saver": @YES,
        },
    };
}

- (NSString *)describePreset:(NSDictionary<NSString *, id> *)preset {
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    for (NSString *key in [preset.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
        id value = preset[key];
        NSSet<NSString *> *boolKeys = [NSSet setWithArray:@[
            @"video.max_framerate", @"video.dynamic_resolution",
            @"video.vsync", @"video.moltenvk_fast_math",
            @"video.moltenvk_argument_buffers",
            @"video.moltenvk_smooth_scaling", @"general.battery_saver"]];
        NSString *shown = [boolKeys containsObject:key]
            ? ([value boolValue] ? @"On" : @"Off") : [value description];
        [lines addObject:[NSString stringWithFormat:@"%@ = %@", key, shown]];
    }
    return [lines componentsJoinedByString:@"\n"];
}

- (void)applyPerformancePreset:(NSString *)name {
    NSDictionary<NSString *, id> *preset = [self performancePresets][name];
    NSMutableArray<NSString *> *changed = [NSMutableArray array];
    for (NSString *key in [preset.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
        id old = getPrefObject(key);
        if (![old isEqual:preset[key]]) {
            [changed addObject:[NSString stringWithFormat:@"%@: %@ -> %@",
                key, old ?: @"-", preset[key]]];
        }
        setPrefObject(key, preset[key]);
    }
    [self.tableView reloadData];
    playUISuccessSound();
    playUISuccessHaptic();
    NSString *message = changed.count
        ? [changed componentsJoinedByString:@"\n"]
        : localize(@"preset.already_set", nil);
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:localize(
            [NSString stringWithFormat:@"preset.applied.%@", name], nil)
        message:message preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:localize(@"OK", nil)
        style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)showPerformancePresets {
    NSDictionary *presets = [self performancePresets];
    NSString *message = [NSString stringWithFormat:@"%@\n\n%@\n%@\n\n%@\n%@\n\n%@\n%@",
        localize(@"preset.message", nil),
        localize(@"preset.fps", nil), [self describePreset:presets[@"fps"]],
        localize(@"preset.quality", nil), [self describePreset:presets[@"quality"]],
        localize(@"preset.battery", nil), [self describePreset:presets[@"battery"]]];
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:localize(@"preference.title.performance_preset", nil)
        message:message preferredStyle:UIAlertControllerStyleAlert];
    for (NSString *name in @[@"fps", @"quality", @"battery"]) {
        [alert addAction:[UIAlertAction
            actionWithTitle:localize([NSString stringWithFormat:@"preset.%@", name], nil)
            style:UIAlertActionStyleDefault
            handler:^(UIAlertAction *action) { [self applyPerformancePreset:name]; }]];
    }
    [alert addAction:[UIAlertAction actionWithTitle:localize(@"Cancel", nil)
        style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)showKeyboardShortcuts {
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:localize(@"preference.title.keyboard_shortcuts", nil)
        message:localize(@"shortcut.list", nil)
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:localize(@"OK", nil)
        style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

#pragma mark Custom background / colour

- (void)editCustomBackground {
    UIAlertController *sheet = [UIAlertController
        alertControllerWithTitle:localize(@"preference.title.custom_background", nil)
        message:nil preferredStyle:UIAlertControllerStyleActionSheet];
    [sheet addAction:[UIAlertAction actionWithTitle:localize(@"preference.title.wallpaper_library", nil)
        style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        [self openWallpaperLibrary];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:localize(@"Choose from Photos", nil)
        style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        PHPickerConfiguration *configuration = [[PHPickerConfiguration alloc] init];
        configuration.filter = [PHPickerFilter imagesFilter];
        configuration.selectionLimit = 1;
        PHPickerViewController *picker = [[PHPickerViewController alloc] initWithConfiguration:configuration];
        picker.delegate = self;
        [self presentViewController:picker animated:YES completion:nil];
    }]];
    if (hasCustomBackground()) {
        [sheet addAction:[UIAlertAction actionWithTitle:localize(@"Remove background", nil)
            style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
            clearCustomBackground();
            playUITapSound();
            playUISelectionHaptic();
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:localize(@"Cancel", nil)
        style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = self.view;
    sheet.popoverPresentationController.sourceRect = CGRectMake(
        CGRectGetMidX(self.view.bounds), CGRectGetMidY(self.view.bounds), 1, 1);
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)picker:(PHPickerViewController *)picker didFinishPicking:(NSArray<PHPickerResult *> *)results {
    [picker dismissViewControllerAnimated:YES completion:nil];
    NSItemProvider *provider = results.firstObject.itemProvider;
    if (![provider canLoadObjectOfClass:UIImage.class]) return;
    [provider loadObjectOfClass:UIImage.class completionHandler:^(__kindof id<NSItemProviderReading> object, NSError *error) {
        if (![object isKindOfClass:UIImage.class]) return;
        UIImage *source = object;
        // Downscale before saving: a full-resolution photo as a background
        // wastes memory and disk for no visible gain.
        CGFloat maxDimension = 2048;
        CGFloat scale = MIN(1.0, maxDimension / MAX(source.size.width, source.size.height));
        CGSize target = CGSizeMake(round(source.size.width * scale), round(source.size.height * scale));
        UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:target];
        UIImage *resized = [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
            [source drawInRect:CGRectMake(0, 0, target.width, target.height)];
        }];
        NSData *jpeg = UIImageJPEGRepresentation(resized, 0.85);
        dispatch_async(dispatch_get_main_queue(), ^{
            NSError *writeError;
            if (!jpeg || ![jpeg writeToFile:getCustomBackgroundPath()
                                    options:NSDataWritingAtomic error:&writeError]) {
                playUIErrorSound();
                playUIErrorHaptic();
                showDialog(localize(@"Error", nil),
                           writeError.localizedDescription ?: localize(@"Could not save the background image.", nil));
                return;
            }
            setPrefBool(@"general.custom_background", YES);
            setPrefObject(@"general.wallpaper_id", @""); // a photo, not a bundled wallpaper
            applyCustomTheme();
            playUISuccessSound();
            playUISuccessHaptic();
        });
    }];
}

- (void)editCustomColor {
    UIAlertController *sheet = [UIAlertController
        alertControllerWithTitle:localize(@"preference.title.custom_color", nil)
        message:nil preferredStyle:UIAlertControllerStyleActionSheet];
    [sheet addAction:[UIAlertAction actionWithTitle:localize(@"Pick a color", nil)
        style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        UIColorPickerViewController *picker = [[UIColorPickerViewController alloc] init];
        picker.delegate = self;
        picker.supportsAlpha = NO;
        picker.selectedColor = getAccentColor();
        [self presentViewController:picker animated:YES completion:nil];
    }]];
    if (getCustomAccentColor()) {
        [sheet addAction:[UIAlertAction actionWithTitle:localize(@"Reset to default", nil)
            style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
            setPrefObject(@"general.custom_color", @"");
            applyCustomTheme();
            [self.tableView reloadData];
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:localize(@"Cancel", nil)
        style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = self.view;
    sheet.popoverPresentationController.sourceRect = CGRectMake(
        CGRectGetMidX(self.view.bounds), CGRectGetMidY(self.view.bounds), 1, 1);
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)colorPickerViewControllerDidSelectColor:(UIColorPickerViewController *)viewController {
    CGFloat red = 0, green = 0, blue = 0, alpha = 0;
    if (![viewController.selectedColor getRed:&red green:&green blue:&blue alpha:&alpha]) return;
    NSString *hex = [NSString stringWithFormat:@"#%02X%02X%02X",
        (int)round(red * 255), (int)round(green * 255), (int)round(blue * 255)];
    setPrefObject(@"general.custom_color", hex);
    applyCustomTheme(); // live: window tint + Play capsule update immediately
}

- (void)editCurseForgeKey {
    // Optional by design: CurseForge works with no key through the public mirror.
    // A key only makes it faster, so nothing here is required or nagged for.
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:localize(@"preference.title.curseforge_api_key", nil) message:localize(@"preference.description.curseforge_api_key", nil) preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.secureTextEntry = YES; field.autocorrectionType = UITextAutocorrectionTypeNo;
        field.autocapitalizationType = UITextAutocapitalizationTypeNone;
        field.textContentType = @"";
        field.placeholder = [CurseForgeAPI apiKey].length ? localize(@"content.curseforge.key_present", nil) : localize(@"content.curseforge.key_placeholder", nil);
    }];
    [alert addAction:[UIAlertAction actionWithTitle:localize(@"Cancel", nil) style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:localize(@"Save", nil) style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        NSString *key = [alert.textFields.firstObject.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (!key.length) return;
        NSError *error;
        if (![CurseForgeAPI setAPIKey:key error:&error]) showDialog(localize(@"Error", nil), error.localizedDescription);
    }]];
    if ([CurseForgeAPI apiKey].length) [alert addAction:[UIAlertAction actionWithTitle:localize(@"content.curseforge.remove_key", nil) style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
        NSError *error;
        if (![CurseForgeAPI setAPIKey:@"" error:&error]) showDialog(localize(@"Error", nil), error.localizedDescription);
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)openWallpaperLibrary {
    UICollectionViewFlowLayout *layout = [[UICollectionViewFlowLayout alloc] init];
    layout.minimumInteritemSpacing = 14;
    layout.minimumLineSpacing = 14;
    layout.sectionInset = UIEdgeInsetsMake(16, 16, 16, 16);
    AMWallpaperLibraryViewController *library =
        [[AMWallpaperLibraryViewController alloc] initWithCollectionViewLayout:layout];
    UINavigationController *nav =
        [[UINavigationController alloc] initWithRootViewController:library];
    nav.modalPresentationStyle = UIModalPresentationFormSheet;
    [self presentViewController:nav animated:YES completion:nil];
}

@end

// Built-in wallpaper picker: previews are generated in code, tapping one
// applies it instantly through the custom-background mechanism (the
// picker stays open so the checkmark and live background confirm it).
// The first cell is the default/no-background reset; a custom photo
// picked from Photos keeps working and simply leaves every bundled
// wallpaper unchecked.
@implementation AMWallpaperLibraryViewController

- (NSArray<NSDictionary *> *)items {
    return [@[@{@"id": @"", @"title": localize(@"Default", nil)}]
        arrayByAddingObjectsFromArray:bundledWallpapers()];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = localize(@"preference.title.wallpaper_library", nil);
    self.collectionView.backgroundColor = UIColor.systemGroupedBackgroundColor;
    [self.collectionView registerClass:UICollectionViewCell.class
            forCellWithReuseIdentifier:@"wallpaper"];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemDone
                             target:self action:@selector(closeLibrary)];
    if (hasCustomBackground()) {
        self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc]
            initWithTitle:localize(@"Remove background", nil)
                    style:UIBarButtonItemStylePlain
                   target:self action:@selector(removeBackground)];
        self.navigationItem.leftBarButtonItem.tintColor = UIColor.systemRedColor;
    }
}

- (void)closeLibrary {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)removeBackground {
    clearCustomBackground();
    playUITapSound();
    playUISelectionHaptic();
    self.navigationItem.leftBarButtonItem = nil;
    [self.collectionView reloadData];
}

- (NSInteger)collectionView:(UICollectionView *)collectionView
     numberOfItemsInSection:(NSInteger)section {
    return self.items.count;
}

- (CGSize)collectionView:(UICollectionView *)collectionView
                  layout:(UICollectionViewLayout *)layout
  sizeForItemAtIndexPath:(NSIndexPath *)indexPath {
    CGFloat available = collectionView.bounds.size.width - 46;
    CGFloat columns = available > 560 ? 3 : 2;
    CGFloat itemWidth = floor((available - (columns - 1) * 14) / columns);
    return CGSizeMake(itemWidth, itemWidth * 1.45);
}

- (UICollectionViewCell *)collectionView:(UICollectionView *)collectionView
                  cellForItemAtIndexPath:(NSIndexPath *)indexPath {
    UICollectionViewCell *cell = [collectionView
        dequeueReusableCellWithReuseIdentifier:@"wallpaper" forIndexPath:indexPath];
    for (UIView *subview in cell.contentView.subviews) {
        [subview removeFromSuperview];
    }
    NSDictionary *item = self.items[indexPath.item];
    NSString *wallpaperID = item[@"id"];
    BOOL isDefault = wallpaperID.length == 0;
    BOOL selected = isDefault ? !hasCustomBackground()
        : [getBundledWallpaperID() isEqualToString:wallpaperID] && hasCustomBackground();

    cell.contentView.layer.cornerRadius = 16;
    cell.contentView.layer.cornerCurve = kCACornerCurveContinuous;
    cell.contentView.clipsToBounds = YES;
    cell.contentView.layer.borderWidth = selected ? 3 : 0;
    cell.contentView.layer.borderColor = getAccentColor().CGColor;
    cell.contentView.backgroundColor = UIColor.secondarySystemGroupedBackgroundColor;

    UIImageView *preview = [[UIImageView alloc] init];
    preview.contentMode = UIViewContentModeScaleAspectFill;
    preview.clipsToBounds = YES;
    preview.translatesAutoresizingMaskIntoConstraints = NO;
    if (isDefault) {
        preview.image = [UIImage systemImageNamed:@"slash.circle"];
        preview.tintColor = UIColor.secondaryLabelColor;
        preview.contentMode = UIViewContentModeCenter;
    } else {
        preview.image = bundledWallpaperImage(wallpaperID, CGSizeMake(360, 640));
    }
    [cell.contentView addSubview:preview];

    UILabel *nameLabel = [[UILabel alloc] init];
    nameLabel.text = item[@"title"];
    nameLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
    nameLabel.textColor = isDefault ? UIColor.labelColor : UIColor.whiteColor;
    nameLabel.backgroundColor = isDefault ? UIColor.clearColor
        : [UIColor.blackColor colorWithAlphaComponent:0.45];
    nameLabel.textAlignment = NSTextAlignmentCenter;
    nameLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [cell.contentView addSubview:nameLabel];

    [NSLayoutConstraint activateConstraints:@[
        [preview.leadingAnchor constraintEqualToAnchor:cell.contentView.leadingAnchor],
        [preview.trailingAnchor constraintEqualToAnchor:cell.contentView.trailingAnchor],
        [preview.topAnchor constraintEqualToAnchor:cell.contentView.topAnchor],
        [preview.bottomAnchor constraintEqualToAnchor:cell.contentView.bottomAnchor],
        [nameLabel.leadingAnchor constraintEqualToAnchor:cell.contentView.leadingAnchor],
        [nameLabel.trailingAnchor constraintEqualToAnchor:cell.contentView.trailingAnchor],
        [nameLabel.bottomAnchor constraintEqualToAnchor:cell.contentView.bottomAnchor],
        [nameLabel.heightAnchor constraintEqualToConstant:32],
    ]];

    if (selected) {
        UIImageView *checkmark = [[UIImageView alloc]
            initWithImage:[UIImage systemImageNamed:@"checkmark.circle.fill"]];
        checkmark.tintColor = getAccentColor();
        checkmark.backgroundColor = UIColor.whiteColor;
        checkmark.layer.cornerRadius = 13;
        checkmark.clipsToBounds = YES;
        checkmark.translatesAutoresizingMaskIntoConstraints = NO;
        [cell.contentView addSubview:checkmark];
        [NSLayoutConstraint activateConstraints:@[
            [checkmark.topAnchor constraintEqualToAnchor:cell.contentView.topAnchor constant:8],
            [checkmark.trailingAnchor constraintEqualToAnchor:cell.contentView.trailingAnchor constant:-8],
            [checkmark.widthAnchor constraintEqualToConstant:26],
            [checkmark.heightAnchor constraintEqualToConstant:26],
        ]];
    }
    cell.isAccessibilityElement = YES;
    cell.accessibilityLabel = item[@"title"];
    cell.accessibilityTraits = UIAccessibilityTraitButton |
        (selected ? UIAccessibilityTraitSelected : 0);
    return cell;
}

- (void)collectionView:(UICollectionView *)collectionView
    didSelectItemAtIndexPath:(NSIndexPath *)indexPath {
    NSDictionary *item = self.items[indexPath.item];
    NSString *wallpaperID = item[@"id"];
    if (wallpaperID.length == 0) {
        [self removeBackground];
        return;
    }
    if (applyBundledWallpaper(wallpaperID)) {
        if (!self.navigationItem.leftBarButtonItem) {
            self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc]
                initWithTitle:localize(@"Remove background", nil)
                        style:UIBarButtonItemStylePlain
                       target:self action:@selector(removeBackground)];
            self.navigationItem.leftBarButtonItem.tintColor = UIColor.systemRedColor;
        }
        [collectionView reloadData];
    }
}

@end
