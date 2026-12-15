package net.kdt.pojavlaunch;

import java.io.File;
import java.lang.reflect.Method;
import java.util.Locale;
import java.util.Map;
import net.minecraftforge.fml.relauncher.IFMLLoadingPlugin;

/**
 * Distant Horizons connector activation that survives Essential's
 * relaunch.
 *
 * The previous approach injected a --tweakClass tweaker. It ran in the
 * first launch and called DistantHorizonsMixinConnector.connect(), but
 * Essential then relaunches the game with its own Mixin fork and a
 * rebuilt tweak-class list that drops ours, so the DH mixin
 * registration landed in the discarded first environment and DH stayed
 * inert. Coremods, unlike tweak classes, are re-discovered from the
 * mods folder in the relaunched environment and their injectData runs
 * there (device log, build 56: MixinBooterPlugin and
 * DistantHorizonsLoadingPlugin both run after the relaunch banner).
 *
 * DhCompat therefore drops this class as a tiny coremod jar
 * (amethyst-dh-compat.jar) into the mods folder only when Essential +
 * Distant Horizons + MixinBooter are all present, and removes it
 * otherwise. As a second guard this plugin re-checks for Essential at
 * runtime and does nothing without it, so a stale jar can never
 * double-register DH next to MixinBooter's own connector discovery.
 * Any failure is logged and launch continues with DH inert, exactly
 * as without this plugin. Compiled against stubs
 * (JavaApp/tweaker-stubs); the stubs are not shipped.
 */
@IFMLLoadingPlugin.MCVersion("1.12.2")
@IFMLLoadingPlugin.SortingIndex(1002)
public final class DhConnectorCorePlugin implements IFMLLoadingPlugin {
    private static boolean connected;

    private static void log(String line) {
        System.out.println(line);
        System.out.flush();
        System.err.println(line);
        System.err.flush();
    }

    public String[] getASMTransformerClass() {
        return new String[0];
    }

    public String getModContainerClass() {
        return null;
    }

    public String getSetupClass() {
        return null;
    }

    public String getAccessTransformerClass() {
        return null;
    }

    public void injectData(Map<String, Object> data) {
        try {
            if (connected) {
                return;
            }
            Object mcLocation = data.get("mcLocation");
            File gameDir = mcLocation instanceof File
                ? (File) mcLocation : new File(".");
            File mods = new File(gameDir, "mods");
            boolean essential = false;
            File dhJar = null;
            File[] files = mods.listFiles();
            if (files != null) {
                for (File f : files) {
                    String n = f.getName().toLowerCase(Locale.ROOT);
                    if (!f.isFile() || !n.endsWith(".jar")
                            || n.endsWith(".jar.disabled")) {
                        continue;
                    }
                    if (n.contains("essential")) essential = true;
                    if (n.contains("distanthorizons")) dhJar = f;
                }
            }
            if (!essential) {
                log("[Amethyst] DH connector coremod: Essential not present, skipping"
                    + " (MixinBooter discovers the DH connector itself)");
                return;
            }
            if (dhJar == null) {
                log("[Amethyst] DH connector coremod: Distant Horizons jar not found in "
                    + mods);
                return;
            }
            log("[Amethyst] DH connector tweaker active");
            log("[Amethyst] DH connector coremod: running in post-relaunch environment");
            ClassLoader classLoader = getClass().getClassLoader();
            // DH's jar may not be a classloader source yet depending on
            // coremod ordering; adding it is harmless if it already is.
            try {
                Method addURL = classLoader.getClass()
                    .getMethod("addURL", java.net.URL.class);
                addURL.invoke(classLoader, dhJar.toURI().toURL());
            } catch (Throwable ignored) {
                // Relaunch classloader may not expose addURL; the DH jar
                // is a coremod itself, so it should already be a source.
            }
            Class<?> connector = Class.forName(
                "com.seibel.distanthorizons.forge112.DistantHorizonsMixinConnector",
                true, classLoader);
            Object instance = connector.getDeclaredConstructor().newInstance();
            connector.getMethod("connect").invoke(instance);
            connected = true;
            log("[Amethyst] DH connector tweaker: DistantHorizonsMixinConnector.connect() called");
        } catch (Throwable t) {
            // Never crash launch: worst case DH stays inert, as without this plugin.
            log("[Amethyst] DH connector coremod failed (continuing without it): " + t);
            t.printStackTrace();
        }
    }
}
