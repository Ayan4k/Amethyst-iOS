package net.kdt.pojavlaunch;

import java.io.File;
import java.lang.reflect.Method;
import java.util.List;
import java.util.Locale;
import net.minecraft.launchwrapper.ITweaker;
import net.minecraft.launchwrapper.LaunchClassLoader;

/**
 * Injected only when Essential + Distant Horizons + MixinBooter are all
 * present. Essential's relaunch shadows Mixin with its own fork, so
 * MixinBooter's service never discovers DH's MixinConnector and DH stays
 * inert. This tweaker calls the connector itself, preserving DH's own
 * conditional registration logic. Compiled against LaunchWrapper stubs
 * (JavaApp/tweaker-stubs); the stubs are not shipped in launcher.jar.
 */
public final class DhConnectorTweaker implements ITweaker {
    private File gameDir;

    private static void log(String line) {
        System.out.println(line);
        System.out.flush();
        System.err.println(line);
        System.err.flush();
    }

    public void acceptOptions(List<String> args, File gameDir, File assetsDir, String profile) {
        this.gameDir = gameDir;
        log("[Amethyst] DH connector tweaker active");
    }

    public void injectIntoClassLoader(LaunchClassLoader classLoader) {
        try {
            File mods = new File(gameDir, "mods");
            File[] files = mods.listFiles();
            File dhJar = null;
            if (files != null) {
                for (File f : files) {
                    String n = f.getName().toLowerCase(Locale.ROOT);
                    if (f.isFile() && n.contains("distanthorizons")
                            && n.endsWith(".jar") && !n.endsWith(".jar.disabled")) {
                        dhJar = f;
                        break;
                    }
                }
            }
            if (dhJar == null) {
                log("[Amethyst] DH connector tweaker: Distant Horizons jar not found in " + mods);
                return;
            }
            // DH's jar is not on the launch classpath yet at tweaker time.
            Method addURL = classLoader.getClass().getMethod("addURL", java.net.URL.class);
            addURL.invoke(classLoader, dhJar.toURI().toURL());
            Class<?> connector = Class.forName(
                "com.seibel.distanthorizons.forge112.DistantHorizonsMixinConnector",
                true, classLoader);
            Object instance = connector.getDeclaredConstructor().newInstance();
            connector.getMethod("connect").invoke(instance);
            log("[Amethyst] DH connector tweaker: DistantHorizonsMixinConnector.connect() called");
        } catch (Throwable t) {
            // Never crash launch: worst case DH stays inert, as without this tweaker.
            log("[Amethyst] DH connector tweaker failed (continuing without it): " + t);
            t.printStackTrace();
        }
    }

    public String getLaunchTarget() {
        return null;
    }

    public String[] getLaunchArguments() {
        return new String[0];
    }
}
