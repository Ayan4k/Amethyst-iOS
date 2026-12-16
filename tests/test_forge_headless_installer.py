import pathlib
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]


def read(path):
    return (ROOT / path).read_text()


class ForgeHeadlessInstallerTests(unittest.TestCase):
    def test_forge_install_stays_in_launcher(self):
        forge = read("Natives/installer/ForgeInstallViewController.m")
        self.assertIn("installForgeHeadlessWithPath", forge)
        self.assertIn("Installing in the background", forge)
        self.assertIn("Installation Complete", forge)
        self.assertIn("Installation Failed", forge)
        self.assertNotIn("enterModInstallerWithPath", forge)

    def test_installer_runs_console_client_action_headless(self):
        nav = read("Natives/LauncherNavigationController.m")
        launcher = read("Natives/JavaLauncher.m")
        self.assertIn('"--installClient"', nav)
        self.assertIn("launchHeadlessInstallerJVM", nav)
        self.assertIn("-Djava.awt.headless=true", launcher)
        self.assertIn("[ForgeInstaller] headless install starting", launcher)
        # setupOptions asserts windowWidth/windowHeight; the headless installer
        # has no window, so it must skip game options setup entirely.
        self.assertIn("skipping game options setup for headless install", launcher)
        guard = launcher.index("if (headlessJar) {\n        // The installer has no window")
        setup = launcher.index("[MinecraftOptionUtils setupOptionsAtGameDir")
        self.assertLess(guard, setup)
        # Game javaagents (PatchJNA, Arc DNS injector) are not needed for
        # installation and crash the installer on Java 25, so the headless
        # path must skip them; they stay on the game launch path.
        self.assertIn("skipping game javaagents for headless install", launcher)
        agents = launcher.index("skipping game javaagents for headless install")
        self.assertLess(agents, launcher.index("patchjna_agent.jar"))
        self.assertLess(agents, launcher.index("arc_dns_injector.jar"))

    def test_installer_runs_its_own_main_class_without_launcher_bootstrap(self):
        launcher = read("Natives/JavaLauncher.m")
        # Routing the installer through PojavLauncher loads launcher.jar
        # (UIKit RegisterNatives) and LWJGL 3.3.3, which segfaults the
        # installer JVM on Java 25. The headless path must run the jar's
        # own Main-Class on a classpath containing only the installer jar.
        self.assertIn("AMMainClassForJar", launcher)
        self.assertIn(
            "running installer main class %@ directly, "
            "skipping launcher/LWJGL bootstrap",
            launcher,
        )
        headless_cp = launcher.index("Installer jar only on the classpath")
        game_block = launcher.index("NSString *classpath;", headless_cp)
        pojav = launcher.index('"net.kdt.pojavlaunch.PojavLauncher"')
        self.assertLess(headless_cp, game_block)
        self.assertLess(game_block, pojav)
        headless_block = launcher[headless_cp:game_block]
        self.assertIn("installerMainClass.UTF8String", headless_block)
        self.assertNotIn("librariesPath", headless_block)
        # No LWJGL selection or game properties on the headless path.
        self.assertIn("if (!lwjgl && !headlessJar)", launcher)
        self.assertIn(
            'if (!headlessJar) margv[++margc] = '
            '[NSString stringWithFormat:@"-Dpojav.lwjglVersion=%@"',
            launcher,
        )
        self.assertIn("skipping custom JVM flags for headless install", launcher)

    def test_installer_java_comes_from_target_minecraft_version(self):
        forge = read("Natives/installer/ForgeInstallViewController.m")
        nav = read("Natives/LauncherNavigationController.m")
        launcher = read("Natives/JavaLauncher.m")
        prefs = read("Natives/LauncherPreferences.m")
        defaults = read("Natives/PLPreferences.m")
        # The section's Minecraft version travels to the installer, and the
        # Java floor is the target game's, not the Java 8 installer jar's.
        self.assertIn("minecraftVersion:minecraftVersion", forge)
        self.assertIn("AMRequiredJavaVersionForMinecraftVersion(minecraftVersion)", nav)
        self.assertIn("MAX(jarJavaVersion, targetJavaVersion)", nav)
        self.assertIn("if (major >= 26) return 25;", launcher)
        self.assertIn("return patch >= 5 ? 21 : 17;", launcher)
        # Java 25 must actually be selectable on existing installs.
        self.assertIn('@"25": @"internal"', defaults)
        self.assertIn("java-%d-openjdk", prefs)

    def test_installer_exit_reports_instead_of_closing_app(self):
        hook = read("Natives/main_hook.m")
        self.assertIn("AMBeginHeadlessInstaller", hook)
        self.assertIn("AMFinishHeadlessInstaller(code)", hook)
        self.assertIn("parkHeadlessInstallerThread", hook)

    def test_legacy_forge_installs_natively_without_install_client(self):
        nav = read("Natives/LauncherNavigationController.m")
        # Pre-1.13 SimpleInstaller has no --installClient (client install
        # was GUI-only); it dies with UnrecognizedOptionException. Legacy
        # Forge must install from install_profile.json inside the launcher,
        # while modern Forge keeps the console action.
        self.assertIn("isLegacyForgeMinecraftVersion", nav)
        self.assertIn("parts[1].integerValue <= 12", nav)
        self.assertIn("installLegacyForgeWithPath", nav)
        self.assertIn('extractDataFromFile:@"install_profile.json"', nav)
        self.assertIn('@"versionInfo"', nav)
        self.assertIn('"--installClient"', nav)
        legacy = nav.index("installLegacyForgeWithPath:path vendor:vendor completion:completion")
        console = nav.index('"--installClient"')
        self.assertLess(legacy, console)


if __name__ == "__main__":
    unittest.main()
