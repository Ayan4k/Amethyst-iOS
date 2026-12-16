import pathlib

ROOT = pathlib.Path(__file__).resolve().parents[1]
T2S = ROOT / "JavaApp/src/launcher/com/mojang/text2speech"


def test_operating_system_stub_exists():
    src = (T2S / "OperatingSystem.java").read_text()
    for name in ("LINUX", "WINDOWS", "MAC_OS", "UNSUPPORTED"):
        assert name in src
    assert "public static OperatingSystem get()" in src


def test_narrator_mac_stub_exists():
    assert "class NarratorMac extends NarratorDummy" in (T2S / "NarratorMac.java").read_text()


def test_narrator_modern_api():
    src = (T2S / "Narrator.java").read_text()
    assert "say(final String msg, final boolean interrupt, final float volume)" in src
    assert "default boolean active()" in src
    assert "Narrator EMPTY" in src


def test_version_is_5_1():
    assert "<string>5.1</string>" in (ROOT / "Natives/Info.plist").read_text()
    assert "VERSION     := 5.1" in (ROOT / "Makefile").read_text()
    assert 'AMETHYST_CURRENT_RELEASE @"5.1"' in (
        ROOT / "Natives/LauncherMenuViewController.m"
    ).read_text()
