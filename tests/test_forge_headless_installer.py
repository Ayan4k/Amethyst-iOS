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

    def test_installer_exit_reports_instead_of_closing_app(self):
        hook = read("Natives/main_hook.m")
        self.assertIn("AMBeginHeadlessInstaller", hook)
        self.assertIn("AMFinishHeadlessInstaller(code)", hook)
        self.assertIn("parkHeadlessInstallerThread", hook)


if __name__ == "__main__":
    unittest.main()
