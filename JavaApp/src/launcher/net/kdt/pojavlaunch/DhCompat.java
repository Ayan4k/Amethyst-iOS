package net.kdt.pojavlaunch;

import java.io.File;
import java.nio.charset.Charset;
import java.nio.file.Files;
import java.util.List;
import java.util.Locale;

/**
 * Distant Horizons compatibility for Amethyst.
 *
 * Essential relaunches the game with its own Mixin fork, so MixinBooter's
 * Mixin service never becomes active and Distant Horizons' MixinConnector
 * (declared in its jar manifest) is never discovered: DH loads but its
 * mixins never register. When Essential + Distant Horizons + MixinBooter
 * are all present we inject DhConnectorTweaker, which calls the connector
 * itself. Separately, DH's generic object renderer crashes on this
 * platform (it detects macOS, leaves the renderer unprepared, then throws
 * an NPE and disables itself), so generic rendering is forced off in
 * DH's config before launch whenever DH is present.
 */
public final class DhCompat {
    private DhCompat() {}

    private static void log(String line) {
        System.out.println(line);
        System.out.flush();
    }

    private static boolean isJar(String name) {
        String n = name.toLowerCase(Locale.ROOT);
        return n.endsWith(".jar") && !n.endsWith(".jar.disabled");
    }

    /** Returns true if the DH connector tweaker should be injected. */
    public static boolean prepare(File gameDir) {
        boolean essential = false, distantHorizons = false, mixinBooter = false;
        try {
            File mods = new File(gameDir, "mods");
            File[] files = mods.listFiles();
            if (files != null) {
                for (File f : files) {
                    if (!f.isFile() || !isJar(f.getName())) continue;
                    String n = f.getName().toLowerCase(Locale.ROOT);
                    if (n.contains("essential")) essential = true;
                    if (n.contains("distanthorizons")) distantHorizons = true;
                    if (n.contains("mixinbooter")) mixinBooter = true;
                }
            }
        } catch (Throwable t) {
            log("[Amethyst] DH compat: mods scan failed: " + t);
            return false;
        }
        log("[Amethyst] DH compat: essential=" + essential
            + " distantHorizons=" + distantHorizons + " mixinBooter=" + mixinBooter);
        if (distantHorizons) {
            seedConfig(gameDir);
        }
        boolean inject = essential && distantHorizons && mixinBooter;
        log("[Amethyst] DH compat: connector tweaker " + (inject ? "will be injected" : "not needed"));
        return inject;
    }

    /**
     * Force [client.advanced.graphics.genericRendering] enableRendering=false
     * in config/DistantHorizons.toml, preserving everything else in the file.
     * Idempotent; failures are logged and never block launch.
     */
    private static void seedConfig(File gameDir) {
        try {
            File config = new File(new File(gameDir, "config"), "DistantHorizons.toml");
            String section = "[client.advanced.graphics.genericRendering]";
            if (!config.isFile()) {
                config.getParentFile().mkdirs();
                String content = section + "\n\tenableRendering = false\n";
                Files.write(config.toPath(), content.getBytes(Charset.forName("UTF-8")));
                log("[Amethyst] DH compat: seeded " + config.getPath()
                    + " with generic rendering disabled");
                return;
            }
            List<String> lines = Files.readAllLines(config.toPath(), Charset.forName("UTF-8"));
            boolean inSection = false, foundSection = false, changed = false;
            for (int i = 0; i < lines.size(); i++) {
                String trimmed = lines.get(i).trim();
                if (trimmed.startsWith("[")) {
                    inSection = trimmed.equals(section);
                    if (inSection) foundSection = true;
                    continue;
                }
                if (inSection && trimmed.startsWith("enableRendering")) {
                    String replacement = "\tenableRendering = false";
                    if (!lines.get(i).equals(replacement)) {
                        lines.set(i, replacement);
                        changed = true;
                    }
                    inSection = false; // only the first key in the section
                    foundSection = true;
                    // mark handled by clearing section search below
                    lines.set(i, replacement);
                    writeIfChanged(config, lines, changed);
                    log("[Amethyst] DH compat: generic rendering "
                        + (changed ? "disabled in existing config" : "already disabled"));
                    return;
                }
            }
            if (!foundSection) {
                lines.add("");
                lines.add(section);
                lines.add("\tenableRendering = false");
                writeIfChanged(config, lines, true);
                log("[Amethyst] DH compat: appended generic rendering section (disabled)");
            } else {
                // Section exists but has no enableRendering key: insert after its header.
                for (int i = 0; i < lines.size(); i++) {
                    if (lines.get(i).trim().equals(section)) {
                        lines.add(i + 1, "\tenableRendering = false");
                        break;
                    }
                }
                writeIfChanged(config, lines, true);
                log("[Amethyst] DH compat: inserted enableRendering = false");
            }
        } catch (Throwable t) {
            log("[Amethyst] DH compat: config seeding failed (continuing): " + t);
        }
    }

    private static void writeIfChanged(File config, List<String> lines, boolean changed)
            throws Exception {
        if (!changed) return;
        StringBuilder sb = new StringBuilder();
        for (String line : lines) sb.append(line).append("\n");
        Files.write(config.toPath(), sb.toString().getBytes(Charset.forName("UTF-8")));
    }
}
