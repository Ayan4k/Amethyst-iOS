import pathlib
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]


def read(path):
    return (ROOT / path).read_text()


class LoopbackVPNTests(unittest.TestCase):
    def test_responder_is_built_into_host(self):
        cmake = read("Natives/CMakeLists.txt")
        self.assertIn("jit/LoopbackVPN.m", cmake)
        self.assertIn("jit/wg_loopback.c", cmake)

    def test_responder_starts_before_jit_helper(self):
        builtin = read("Natives/jit/BuiltinJIT.m")
        self.assertLess(
            builtin.index("[LoopbackVPN.shared start]"),
            builtin.rindex("[helper beginExtensionRequestWithInputItems"),
        )

    def test_loopback_timeout_becomes_vpn_instruction(self):
        builtin = read("Natives/jit/BuiltinJIT.m")
        strings = read("Natives/resources/en.lproj/Localizable.strings")
        self.assertIn("10.7.0.1", builtin)
        self.assertIn("jit.error.vpn_off", builtin)
        self.assertIn("Turn on the VPN first", strings)
        self.assertIn("LocalDevVPN", strings)
        self.assertIn("WireGuard", strings)
        self.assertIn("Loopback tunnel", strings)

    def test_setup_guides_wireguard_step_by_step(self):
        strings = read("Natives/resources/en.lproj/Localizable.strings")
        for text in [
            "Step 1: Download WireGuard",
            "official WireGuard app from the App Store",
            "Step 2: Import Loopback.conf",
            "Create from file or archive",
            "Step 3: Turn on Loopback",
            "Already have LocalDevVPN?",
        ]:
            self.assertIn(text, strings)

    def test_wireguard_configuration_is_loopback_only(self):
        source = read("Natives/jit/LoopbackVPN.m")
        self.assertIn("Address = 10.7.0.10/24", source)
        self.assertIn("Endpoint = 127.0.0.1:51820", source)
        self.assertIn("AllowedIPs = 10.7.0.1/32", source)
        self.assertIn("Loopback.conf", source)


if __name__ == "__main__":
    unittest.main()
