package net.kdt.patchjna;

import java.io.File;
import java.util.HashSet;
import java.util.Set;

// Simple Voice Chat's opus4j/rnnoise4j/speex4j/lame4j extract their mac-aarch64
// natives into tmp and System.load them from there. On iOS that copy is either
// rejected for its signature (Forge log, 2026-12-20) or crashes inside the Opus
// encoder while sending mic audio (libopus4j+0x36760 on MicrophoneThread,
// 2026-12-22, twice at the same offset). The app ships iOS arm64 builds of the
// same four libraries in Frameworks; VoiceNativeRedirect rewrites the
// System.load call in each library's LibraryLoader to pass the path through
// remap() first, so the load itself still happens from the game's classloader
// (a native library loaded by another classloader cannot link the game's JNI
// methods) but opens the bundled copy instead of the extracted one.
//
// This class is loaded by the bootstrap classloader (premain appends the agent
// jar to it) so every game classloader can resolve it, and it must only use
// java.* classes. remap() never throws: on any doubt it returns the original
// path and the game behaves exactly as it did before.
public final class VoiceNativeRemap {
    private static final String[] LIBRARIES = {
        "libopus4j.dylib",
        "librnnoise4j.dylib",
        "libspeex4j.dylib",
        "liblame4j.dylib"
    };

    private static final Set<String> LOGGED = new HashSet<String>();

    private VoiceNativeRemap() {
    }

    public static String remap(String path) {
        try {
            if (path == null) {
                return null;
            }
            String name = new File(path).getName();
            boolean known = false;
            for (String library : LIBRARIES) {
                if (library.equals(name)) {
                    known = true;
                    break;
                }
            }
            if (!known) {
                return path;
            }
            String bundled = findBundled(name);
            if (bundled == null || bundled.equals(path)) {
                logOnce(name, "[Amethyst] voicechat native " + name
                    + " has no bundled iOS copy, keeping the mod's own library");
                return path;
            }
            logOnce(name, "[Amethyst] voicechat native redirected: " + name + " -> " + bundled);
            return bundled;
        } catch (Throwable t) {
            return path;
        }
    }

    private static String findBundled(String name) {
        // JavaLauncher points this at the app Frameworks folder. Fall back to
        // java.library.path, which always contains Frameworks, so the redirect
        // still works if the property is ever dropped.
        String dirs = System.getProperty("amethyst.voicechat.libs");
        if (dirs == null || dirs.length() == 0) {
            dirs = System.getProperty("java.library.path");
        }
        if (dirs == null) {
            return null;
        }
        for (String dir : dirs.split(File.pathSeparator)) {
            if (dir.length() == 0) {
                continue;
            }
            File candidate = new File(dir, name);
            if (candidate.isFile()) {
                return candidate.getAbsolutePath();
            }
        }
        return null;
    }

    private static void logOnce(String name, String message) {
        synchronized (LOGGED) {
            if (LOGGED.add(name)) {
                System.out.println(message);
            }
        }
    }
}
