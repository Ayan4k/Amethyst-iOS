#pragma once

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

// Shared helpers for the ideas/100 work. Everything here works from AME_HOME
// and the selected instance only, so it stays usable from the launcher, from
// the in-game menu and from a background queue.

#pragma mark - Paths

/// Documents directory of the app (AME_HOME). Empty string when unset.
FOUNDATION_EXPORT NSString *AMIdeasHome(void);
/// AME_HOME/instances, where every game directory lives.
FOUNDATION_EXPORT NSString *AMIdeasInstancesRoot(void);
/// Game directory of the instance that is selected right now.
FOUNDATION_EXPORT NSString *AMIdeasCurrentInstanceDir(void);
/// Game directory for a named instance folder.
FOUNDATION_EXPORT NSString *AMIdeasInstanceDir(NSString *name);
/// Names of the instance folders under AME_HOME/instances, sorted.
FOUNDATION_EXPORT NSArray<NSString *> *AMIdeasInstanceNames(void);

FOUNDATION_EXPORT BOOL AMIdeasEnsureDirectory(NSString *path);
FOUNDATION_EXPORT NSString *AMIdeasHumanBytes(unsigned long long bytes);
FOUNDATION_EXPORT NSString *AMIdeasTimestamp(void);

#pragma mark - JSON

FOUNDATION_EXPORT NSMutableDictionary *_Nullable AMIdeasReadJSON(NSString *path);
FOUNDATION_EXPORT BOOL AMIdeasWriteJSON(NSDictionary *dict, NSString *path);

#pragma mark - Instance sidecar

// Per-instance extras (notes, tags, last played, last session result) live in
// <instance>/amethyst_instance.json so they travel with a copied instance and
// never touch launcher_profiles.json.
FOUNDATION_EXPORT NSMutableDictionary *AMIdeasInstanceMeta(NSString *instanceDir);
FOUNDATION_EXPORT void AMIdeasSetInstanceMeta(NSString *instanceDir, NSString *key, id _Nullable value);

#pragma mark - Mod files

/// A jar in a mods folder is enabled unless it ends in .disabled.
FOUNDATION_EXPORT BOOL AMIdeasModFileEnabled(NSString *fileName);
/// Rename <mods>/x.jar to x.jar.disabled (or back). Returns the new path, or nil.
FOUNDATION_EXPORT NSString *_Nullable AMIdeasSetModFileEnabled(NSString *path, BOOL enabled, NSError **error);

#pragma mark - UI

/// Small transient banner with an optional Undo action, shown over the key window.
FOUNDATION_EXPORT void AMIdeasShowToast(NSString *message, NSString *_Nullable actionTitle, void (^_Nullable action)(void));
/// Topmost presented view controller, for presenting our own screens.
FOUNDATION_EXPORT UIViewController *_Nullable AMIdeasTopViewController(void);

NS_ASSUME_NONNULL_END
