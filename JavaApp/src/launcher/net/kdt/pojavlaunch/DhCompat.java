package net.kdt.pojavlaunch;

import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.FileOutputStream;
import java.io.InputStream;
import java.nio.charset.Charset;
import java.nio.file.Files;
import java.util.List;
import java.util.Locale;
import java.util.jar.Attributes;
import java.util.jar.JarEntry;
import java.util.jar.JarOutputStream;
import java.util.jar.Manifest;

/**
 * Distant Horizons compatibility for Amethyst.
 *
 * Essential relaunches the game with its own Mixin fork, so MixinBooter's
 * Mixin service never becomes active and Distant Horizons' MixinConnector
 * (declared in its jar manifest) is never discovered: DH loads but its
 * mixins never register. When Essential + Distant Horizons + MixinBooter
 * are all present we drop a tiny coremod jar (DhConnectorCorePlugin)
 * into the mods folder, which calls the connector itself. A coremod is
 * used because the earlier --tweakClass tweaker ran in the first launch
 * only: Essential's relaunch rebuilds the tweak-class list without ours,
 * discarding the registration, while coremods are re-discovered from
 * the mods folder and run in the relaunched environment. Separately,
 * DH's generic object renderer crashes on this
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

    /** Coremod jar dropped into mods/ while the compat is needed. */
    static final String COREMOD_JAR_NAME = "Essential-DistantHorizons-Compatibility-Layer.jar";

    /** Names used before the rename; removed so only one copy ever exists. */
    private static final String[] LEGACY_COREMOD_JAR_NAMES = {
        "amethyst-dh-compat.jar",
        "Essential-DistantHorizons-Compat.jar",
    };

    /**
     * Scans the mods folder, seeds DH's config, and installs or removes
     * the DH connector coremod jar. Returns true when the coremod jar
     * is in place. Failures are logged and never block launch; without
     * the jar DH simply stays inert with Essential, as before.
     */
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
        removeLegacyCoremodJar(gameDir);
        boolean inject = essential && distantHorizons && mixinBooter;
        if (inject) {
            boolean installed = installCoremodJar(gameDir);
            log("[Amethyst] DH compat: connector coremod "
                + (installed ? "installed as mods/" + COREMOD_JAR_NAME
                             : "could not be installed, launching without it"));
            return installed;
        }
        removeCoremodJar(gameDir);
        log("[Amethyst] DH compat: connector coremod not needed");
        return false;
    }

    /**
     * Writes mods/Essential-DistantHorizons-Compatibility-Layer.jar containing only
     * DhConnectorCorePlugin (shipped in launcher.jar as a .classdata
     * resource so no launcher classloader defines it) plus a manifest
     * declaring it as an FML coremod. Rewritten every launch so it
     * always matches the installed launcher build.
     */
    private static boolean installCoremodJar(File gameDir) {
        try {
            InputStream in = DhCompat.class.getResourceAsStream(
                "/net/kdt/pojavlaunch/DhConnectorCorePlugin.classdata");
            if (in == null) {
                log("[Amethyst] DH compat: coremod resource missing from launcher.jar");
                return false;
            }
            ByteArrayOutputStream classBytes = new ByteArrayOutputStream();
            try (InputStream src = in) {
                byte[] buf = new byte[8192];
                int n;
                while ((n = src.read(buf)) > 0) classBytes.write(buf, 0, n);
            }
            Manifest manifest = new Manifest();
            Attributes attrs = manifest.getMainAttributes();
            attrs.put(Attributes.Name.MANIFEST_VERSION, "1.0");
            attrs.putValue("FMLCorePlugin", "net.kdt.pojavlaunch.DhConnectorCorePlugin");
            File mods = new File(gameDir, "mods");
            mods.mkdirs();
            // A disabled copy would duplicate the coremod if re-enabled.
            new File(mods, COREMOD_JAR_NAME + ".disabled").delete();
            File jar = new File(mods, COREMOD_JAR_NAME);
            try (JarOutputStream out = new JarOutputStream(
                    new FileOutputStream(jar), manifest)) {
                out.putNextEntry(new JarEntry(
                    "net/kdt/pojavlaunch/DhConnectorCorePlugin.class"));
                out.write(classBytes.toByteArray());
                out.closeEntry();
            }
            return true;
        } catch (Throwable t) {
            log("[Amethyst] DH compat: coremod install failed (continuing): " + t);
            return false;
        }
    }

    /** Removes the pre-rename coremod jar so it never duplicates the new one. */
    private static void removeLegacyCoremodJar(File gameDir) {
        try {
            File mods = new File(gameDir, "mods");
            for (String legacy : LEGACY_COREMOD_JAR_NAMES) {
                for (String name : new String[] {legacy, legacy + ".disabled"}) {
                    File jar = new File(mods, name);
                    if (jar.isFile() && jar.delete()) {
                        log("[Amethyst] DH compat: removed legacy mods/" + name
                            + " (replaced by mods/" + COREMOD_JAR_NAME + ")");
                    }
                }
            }
        } catch (Throwable t) {
            log("[Amethyst] DH compat: legacy coremod removal failed (continuing): " + t);
        }
    }

    /** Removes our coremod jar when the compat is not needed. */
    private static void removeCoremodJar(File gameDir) {
        try {
            File mods = new File(gameDir, "mods");
            for (String name : new String[] {COREMOD_JAR_NAME, COREMOD_JAR_NAME + ".disabled"}) {
                File jar = new File(mods, name);
                if (jar.isFile() && jar.delete()) {
                    log("[Amethyst] DH compat: removed stale mods/" + name);
                }
            }
        } catch (Throwable t) {
            log("[Amethyst] DH compat: coremod removal failed (continuing): " + t);
        }
    }

    /**
     * Force [client.advanced.graphics.genericRendering]
     * enableGenericRendering=false in config/DistantHorizons.toml on every
     * launch, preserving everything else. The real DH key is
     * enableGenericRendering; an earlier build forced a non-existent
     * enableRendering key instead, so a player re-enabling generic
     * rendering in DH settings kept it on. Also drop that stray inserted
     * enableRendering line from this section (it is not a DH key there).
     * Idempotent; failures are logged and never block launch.
     */
    private static void seedConfig(File gameDir) {
        try {
            File config = new File(new File(gameDir, "config"), "DistantHorizons.toml");
            String section = "[client.advanced.graphics.genericRendering]";
            String keyLine = "\t\t\t\tenableGenericRendering = false";
            if (!config.isFile()) {
                config.getParentFile().mkdirs();
                String content = section + "\n" + keyLine + "\n";
                Files.write(config.toPath(), content.getBytes(Charset.forName("UTF-8")));
                log("[Amethyst] DH compat: seeded " + config.getPath()
                    + " with enableGenericRendering=false");
                return;
            }
            List<String> lines = Files.readAllLines(config.toPath(), Charset.forName("UTF-8"));
            boolean inSection = false, foundSection = false, foundKey = false, changed = false;
            for (int i = 0; i < lines.size(); i++) {
                String trimmed = lines.get(i).trim();
                if (trimmed.startsWith("[")) {
                    inSection = trimmed.equals(section);
                    if (inSection) foundSection = true;
                    continue;
                }
                if (!inSection) continue;
                if (trimmed.startsWith("enableGenericRendering")) {
                    foundKey = true;
                    if (!trimmed.equals("enableGenericRendering = false")) {
                        // Keep the file's own indentation.
                        int indent = lines.get(i).length() - lines.get(i).trim().length();
                        lines.set(i, lines.get(i).substring(0, indent)
                            + "enableGenericRendering = false");
                        changed = true;
                    }
                } else if (trimmed.equals("enableRendering = false")) {
                    // Stray key inserted by the earlier build; not a DH key
                    // in this section. Remove it.
                    lines.remove(i);
                    i--;
                    changed = true;
                }
            }
            if (!foundKey) {
                if (!foundSection) {
                    lines.add("");
                    lines.add(section);
                    lines.add(keyLine);
                } else {
                    for (int i = 0; i < lines.size(); i++) {
                        if (lines.get(i).trim().equals(section)) {
                            lines.add(i + 1, keyLine);
                            break;
                        }
                    }
                }
                changed = true;
            }
            writeIfChanged(config, lines, changed);
            log("[Amethyst] DH compat: enableGenericRendering "
                + (changed ? "forced false" : "already false"));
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
