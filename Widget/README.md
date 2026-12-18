# Amethyst home screen widget — ready to wire, not built yet

`AmethystWidget.swift` is a complete WidgetKit widget: last selected
profile, that profile's playtime, total playtime (medium size), and a Play
button deep-linking to `amethyst://play?profile=<name>`. The deep link and
the data feed already work in the app today:

- `Natives/AppDelegate.m` handles `amethyst://play` (and
  `amethyst://play?profile=<name>` / `amethyst://play/<name>`) and mirrors
  last-profile/playtime into the `group.org.angelauramc.amethyst`
  UserDefaults suite on every profile change and foreground/background
  transition.
- The Play flow it lands in is the real one (pre-launch checks included).

What is **not** done is embedding the widget extension in the shipped app,
on purpose:

1. **LiveContainer** (the recommended install path in the README) runs
   Amethyst as a guest app inside LiveContainer's own bundle. A widget
   extension inside a guest `.app` is never registered with the system, so
   it would never appear in the widget gallery for those users.
2. **Free-account sideloading** (SideStore/AltStore) re-signs the app with
   a personal-team provisioning profile. The widget needs its own app ID
   (`org.angelauramc.amethyst.widget`, rewritten by the signer) and both
   app and widget need the `com.apple.security.application-groups`
   entitlement covered by their provisioning profiles for the shared
   defaults suite to actually be shared. The Makefile currently signs
   adhoc with `ldid` and the entitlements in `entitlements.*.xml` have no
   app group; adding one that the signer's profile does not cover risks
   install failures for every sideload user.
3. The build is Makefile + CMake with hand-rolled extension embedding
   (see `scripts/build-stikjit-helper.sh` for the JIT helper appex). A
   widget appex needs the same treatment plus signing order (appex before
   host) and a `scripts/check-bundle-deps.py` pass — doable, but it must
   be device-tested on a direct sideload install before it can ship, and
   it still would not help LiveContainer users.

## Wiring steps (when a direct-sideload build is the target)

1. Build the appex like the JIT helper:
   `xcrun --sdk iphoneos swiftc -sdk <sdk> -target arm64-apple-ios14.0 -swift-version 5 -application-extension -parse-as-library -emit-executable Widget/AmethystWidget.swift -o AmethystWidget`
   linking WidgetKit/SwiftUI (system frameworks, no rpath work needed),
   copy `Widget/Info.plist` beside it, sync version keys from the app
   Info.plist the way `build-stikjit-helper.sh` does.
2. Embed as `PlugIns/AmethystWidget.appex` in the payload step, before the
   bundle is signed; sign the appex binary with
   `Widget/AmethystWidget.entitlements`, and add the same app-group
   entitlement to the host entitlements used for that build flavour only.
3. Confirm the signer (SideStore/AltStore) provisions the app group for
   both bundle IDs on a free account, and that `check-bundle-deps.py`
   passes with the appex present.
4. Device-test: widget appears in the gallery on a direct sideload,
   shows the last profile/playtime after switching profiles and after a
   play session, and its Play button starts the game (or only foregrounds
   it when already running). LiveContainer installs keep working and
   simply never show the widget.

Until then, home screen quick actions (long-press the app icon: static
"Play" plus a dynamic item titled with the last selected profile) and the
`amethyst://play` deep link cover the same one-tap Play path on direct
sideload installs. Inside LiveContainer neither quick actions nor the
widget can attach to the guest app's icon — that is a LiveContainer
limitation, not something the guest bundle can declare its way around.
