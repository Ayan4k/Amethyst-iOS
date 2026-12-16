package com.mojang.text2speech;

import java.util.Locale;

// Stub matching the modern text2speech API (1.17.9+). Minecraft 26.x
// GameNarrator switches on OperatingSystem.get(); without this class a
// fresh install crashes with NoClassDefFoundError. iOS is not a supported
// narrator platform, so get() returns UNSUPPORTED and the game uses
// Narrator.EMPTY.
public enum OperatingSystem {
    LINUX("linux"),
    WINDOWS("win"),
    MAC_OS("mac"),
    UNSUPPORTED(null);

    private final String detectWith;

    OperatingSystem(String detectWith) {
        this.detectWith = detectWith;
    }

    public static OperatingSystem get() {
        String name = System.getProperty("os.name", "").toLowerCase(Locale.ROOT);
        for (OperatingSystem os : values()) {
            if (os.detectWith != null && name.contains(os.detectWith)) {
                return os;
            }
        }
        return UNSUPPORTED;
    }
}
