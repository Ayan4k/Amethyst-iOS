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


if __name__ == "__main__":
    unittest.main()
