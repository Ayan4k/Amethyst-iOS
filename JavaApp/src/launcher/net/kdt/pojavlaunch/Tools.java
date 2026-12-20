package net.kdt.pojavlaunch;

import android.util.ArrayMap;
import com.google.gson.Gson;
import com.google.gson.GsonBuilder;
import java.io.BufferedInputStream;
import java.io.BufferedOutputStream;
import java.io.BufferedWriter;
import java.io.File;
import java.io.FileFilter;
import java.io.FileInputStream;
import java.io.FileNotFoundException;
import java.io.FileOutputStream;
import java.io.FileWriter;
import java.io.InputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.io.PrintWriter;
import java.io.StringWriter;
import java.lang.reflect.Field;
import java.lang.reflect.Method;
import java.net.HttpURLConnection;
import java.net.URL;
import java.net.URLClassLoader;
import java.nio.charset.Charset;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;
import java.util.Map;
import net.kdt.pojavlaunch.uikit.UIKit;
import net.kdt.pojavlaunch.utils.JSONUtils;
import net.kdt.pojavlaunch.value.DependentLibrary;
import net.kdt.pojavlaunch.value.MinecraftAccount;
import net.kdt.pojavlaunch.value.MinecraftLibraryArtifact;

public final class Tools {
    public static final Gson GLOBAL_GSON = new GsonBuilder().setPrettyPrinting().create();

    public static final String DIR_BUNDLE = System.getenv("BUNDLE_PATH"); // path to "PojavLauncher.app"
    public static final String DIR_GAME_HOME = System.getenv("AME_HOME");
    public static final String DIR_GAME_NEW = System.getenv("GAME_DIR"); // path to "Library/Application Support/minecraft"
    public static final String DIR_GAME_PROFILE = System.getProperty("user.dir");
    
    public static final String DIR_APP_DATA = System.getenv("AME_HOME");
    public static final String DIR_ACCOUNT_NEW = DIR_APP_DATA + "/accounts";

    // New since 2.4.2
    public static final String DIR_HOME_VERSION = DIR_GAME_NEW + "/versions";
    public static final String DIR_HOME_LIBRARY = DIR_GAME_NEW + "/libraries";

    public static final String ASSETS_PATH = DIR_GAME_NEW + "/assets";
    public static final String OBSOLETE_RESOURCES_PATH=DIR_GAME_NEW + "/resources";

    public static void launchMinecraft(MinecraftAccount profile, final JMinecraftVersionList.Version versionInfo) throws Throwable {
        String[] launchArgs = getMinecraftArgs(profile, versionInfo);
        try {
            // Installs/removes the DH connector coremod jar in mods/ and
            // seeds DH's config; see DhCompat. A coremod is used because
            // Essential's relaunch drops injected --tweakClass tweakers.
            DhCompat.prepare(new File(Tools.DIR_GAME_PROFILE));
        } catch (Throwable t) {
            log("[Amethyst] DH compat preparation failed (continuing): " + t);
        }
        // System.out.println("Minecraft Args: " + Arrays.toString(launchArgs));

        final String launchClassPath = generateLaunchClassPath(versionInfo);

        System.out.println("Args init finished. Now starting game");

        PojavClassLoader loader = (PojavClassLoader) ClassLoader.getSystemClassLoader();
        // add launcher.jar itself
        for (String s : System.getProperty("java.class.path").split(":")) {
            loader.appendToClassPathForInstrumentation(s);
        }
        for (String s : launchClassPath.split(":")) {
            if (!s.isEmpty()) {
                loader.addURL(new File(s).toURI().toURL());
            }
        }

        preloadSignedBlaze3dPackages(loader, launchClassPath);

        Class<?> clazz = loader.loadClass(versionInfo.mainClass);
        Method method = clazz.getMethod("main", String[].class);
        installShutdownDump(Thread.currentThread());
        long mainStart = System.currentTimeMillis();
        try {
            method.invoke(null, new Object[]{launchArgs});
            log("[Amethyst] Main.main returned normally");
            // Old versions (pre-1.7, e.g. 1.2.5/1.5.2/1.6.x) do not run
            // the game on the main thread: Minecraft.main spawns a
            // "Minecraft main thread" and returns immediately. Exiting
            // here killed the game before it ever opened (Mohamed's
            // 1.5.2 log on build #94 ends right after Main returned).
            // Wait for that thread; modern versions run inline, so by
            // the time Main returns the game is really over and no
            // such thread exists.
            waitForSpawnedGameThread(mainStart);
            // The game has already saved and stopped by the time Main
            // returns, but non-daemon threads (executors, sound, log4j)
            // keep the JVM alive with the destroyed Metal view on
            // screen: Mohamed's build #47 log sits on that black screen
            // from Main returning at 14:52:35 until the SDL exit
            // watchdog forces exit(0) five seconds later. Exit now
            // instead; shutdown hooks still run, but the thread dump
            // below is skipped for a normal quit.
            normalMainReturn = true;
            System.out.flush();
            System.err.flush();
            System.exit(0);
        } catch (java.lang.reflect.InvocationTargetException e) {
            Throwable cause = e.getCause() != null ? e.getCause() : e;
            log("[Amethyst] Main.main threw " + cause);
            cause.printStackTrace();
            throw cause;
        }
    }

    private static Thread findSpawnedGameThread() {
        for (Thread thread : Thread.getAllStackTraces().keySet()) {
            if (thread != Thread.currentThread() && thread.isAlive()
                    && "Minecraft main thread".equals(thread.getName())) {
                return thread;
            }
        }
        return null;
    }

    private static void waitForSpawnedGameThread(long mainStart) {
        Thread gameThread = findSpawnedGameThread();
        if (gameThread == null && System.currentTimeMillis() - mainStart < 60000L) {
            // Main returned quickly, which is what old versions do
            // after spawning the game thread. Give it a moment to
            // appear before deciding the game is really over. A
            // modern version quit this fast pays at most this wait.
            long deadline = System.currentTimeMillis() + 3000L;
            while (gameThread == null && System.currentTimeMillis() < deadline) {
                try {
                    Thread.sleep(100L);
                } catch (InterruptedException e) {
                    Thread.currentThread().interrupt();
                    return;
                }
                gameThread = findSpawnedGameThread();
            }
        }
        if (gameThread == null) {
            return;
        }
        log("[Amethyst] game thread \"" + gameThread.getName()
            + "\" still running after Main returned, waiting for it");
        while (gameThread.isAlive()) {
            try {
                gameThread.join();
            } catch (InterruptedException e) {
                Thread.currentThread().interrupt();
                log("[Amethyst] interrupted while waiting for the game thread");
                return;
            }
        }
        log("[Amethyst] game thread finished");
    }

    // The metallum agent defines unsigned mirror classes for the
    // com.mojang.blaze3d.* packages into this loader. The game jar is
    // signed, so if a mirror is defined before any signed class from the
    // same package, the package is poisoned: the first real game class
    // loaded afterwards (e.g. blaze3d.buffers.Std140SizeCalculator from
    // RenderSystem.<clinit>) dies with "signer information does not match
    // signer information of other classes in the same package". The agent
    // already skips its mirrors for packages that already hold signed
    // classes (its [BLAZE3D-SIGNER] path), but that only triggers for
    // packages the game happened to load first. Loading one signed class
    // from every mirrored package up front makes the skip deterministic:
    // mirrors are skipped and every blaze3d class resolves from the
    // signed game jar. Classes are loaded, not initialized.
    private static void preloadSignedBlaze3dPackages(ClassLoader loader, String launchClassPath) {
        if (!"1".equals(System.getenv("AME_METALLUM"))) return;
        // Do not guess representative class names: they change between game
        // versions (on 26.4 only 2 of 13 guessed names existed, the rest
        // were ClassNotFound and their packages stayed poisonable). Scan
        // the actual launch classpath jars for blaze3d classes and load
        // one signed class from every package that is really there.
        java.util.Map<String, java.util.List<String>> byPackage =
            new java.util.TreeMap<String, java.util.List<String>>();
        String[] paths = (launchClassPath + ":" + System.getProperty("java.class.path")).split(":");
        for (String path : paths) {
            if (path.isEmpty() || !path.endsWith(".jar")) continue;
            java.util.jar.JarFile jar = null;
            try {
                jar = new java.util.jar.JarFile(path);
                java.util.Enumeration<java.util.jar.JarEntry> entries = jar.entries();
                while (entries.hasMoreElements()) {
                    String entry = entries.nextElement().getName();
                    if (!entry.startsWith("com/mojang/blaze3d/") || !entry.endsWith(".class")) continue;
                    String className = entry.substring(0, entry.length() - 6).replace('/', '.');
                    if (className.contains("$") || className.endsWith(".package-info")
                            || className.endsWith(".module-info")) continue;
                    int dot = className.lastIndexOf('.');
                    String pkg = className.substring(0, dot);
                    java.util.List<String> list = byPackage.get(pkg);
                    if (list == null) {
                        list = new ArrayList<String>();
                        byPackage.put(pkg, list);
                    }
                    if (!list.contains(className)) list.add(className);
                }
            } catch (Throwable t) {
                log("[Metallum] blaze3d scan skipped " + path + ": " + t);
            } finally {
                if (jar != null) try { jar.close(); } catch (Throwable ignored) {}
            }
        }
        int loaded = 0;
        for (java.util.Map.Entry<String, java.util.List<String>> e : byPackage.entrySet()) {
            boolean ok = false;
            for (String name : e.getValue()) {
                try {
                    Class.forName(name, false, loader);
                    ok = true;
                    break;
                } catch (Throwable t) {
                    // try the next class in the same package
                }
            }
            if (ok) loaded++;
            else log("[Metallum] signed-package preload failed for " + e.getKey());
        }
        log("[Metallum] preloaded signed blaze3d packages " + loaded + "/" + byPackage.size()
            + " so agent mirrors are skipped (signer guard)");
    }

    private static void log(String line) {
        System.out.println(line);
        System.out.flush();
        System.err.println(line);
        System.err.flush();
    }

    private static volatile StackTraceElement[] lastGameThreadFrames;
    private static volatile boolean normalMainReturn;

    private static void dumpThread(Thread thread, StackTraceElement[] frames) {
        log("[Amethyst] thread \"" + thread.getName() + "\" state=" + thread.getState()
            + " daemon=" + thread.isDaemon() + " alive=" + thread.isAlive());
        for (StackTraceElement frame : frames) {
            log("[Amethyst]     at " + frame);
        }
    }

    private static void dumpAllThreads(String why) {
        try {
            Map<Thread, StackTraceElement[]> all = Thread.getAllStackTraces();
            log("[Amethyst] " + why + ", live threads=" + all.size());
            for (Map.Entry<Thread, StackTraceElement[]> entry : all.entrySet()) {
                dumpThread(entry.getKey(), entry.getValue());
            }
            StackTraceElement[] game = lastGameThreadFrames;
            if (game != null && game.length > 0) {
                log("[Amethyst] last known frames of the game thread:");
                for (StackTraceElement frame : game) {
                    log("[Amethyst]     at " + frame);
                }
            }
        } catch (Throwable t) {
            log("[Amethyst] thread dump failed: " + t);
        }
    }

    // the game can end without an exception and without a crash report. sample the game thread while
    // it runs, so its frames survive the moment it ends, and dump everything when the jvm goes down
    private static void installShutdownDump(final Thread gameThread) {
        try {
            Thread sampler = new Thread(new Runnable() {
                public void run() {
                    while (true) {
                        try {
                            Thread.sleep(200L);
                        } catch (InterruptedException e) {
                            return;
                        }
                        if (!gameThread.isAlive()) {
                            if (normalMainReturn) {
                                return;
                            }
                            log("[Amethyst] game thread \"" + gameThread.getName() + "\" is gone");
                            dumpAllThreads("after the game thread ended");
                            return;
                        }
                        StackTraceElement[] frames = gameThread.getStackTrace();
                        if (frames.length > 0) {
                            lastGameThreadFrames = frames;
                        }
                    }
                }
            }, "Amethyst game thread sampler");
            sampler.setDaemon(true);
            sampler.start();
            Runtime.getRuntime().addShutdownHook(new Thread(new Runnable() {
                public void run() {
                    // A normal quit already logged Main returning; the
                    // dump is for crashes/hangs, and printing every
                    // thread twice only delays the exit.
                    if (!normalMainReturn) {
                        dumpAllThreads("jvm shutting down");
                    }
                }
            }, "Amethyst shutdown dump"));
        } catch (Throwable t) {
            log("[Amethyst] could not install the thread instrumentation: " + t);
        }
    }

    public static String[] getMinecraftArgs(MinecraftAccount profile, JMinecraftVersionList.Version versionInfo) {
        String username = profile.username.replace("Demo.", "");
        String versionName = versionInfo.id;
        if (versionInfo.inheritsFrom != null) {
            versionName = versionInfo.inheritsFrom;
        }

        File gameDir = new File(Tools.DIR_GAME_PROFILE);
        gameDir.mkdirs();

        Map<String, String> varArgMap = new ArrayMap<String, String>();
        varArgMap.put("auth_session", profile.accessToken); // For legacy versions of MC
        varArgMap.put("auth_access_token", profile.accessToken);
        varArgMap.put("auth_player_name", username);
        varArgMap.put("auth_uuid", profile.profileId.replace("-", ""));
        varArgMap.put("auth_xuid", profile.xuid);
        varArgMap.put("assets_root", Tools.ASSETS_PATH);
        varArgMap.put("assets_index_name", versionInfo.assets);
        varArgMap.put("clientid", profile.clientToken);
        varArgMap.put("game_assets", Tools.ASSETS_PATH);
        varArgMap.put("game_directory", gameDir.getAbsolutePath());
        varArgMap.put("user_properties", "{}");
        varArgMap.put("user_type", "mojang");
        varArgMap.put("version_name", versionName);
        varArgMap.put("version_type", versionInfo.type);
        varArgMap.put("natives_directory", System.getProperty("java.library.path"));

        List<String> minecraftArgs = new ArrayList<String>();
        if (versionInfo.arguments != null) {
            // Support Minecraft 1.13+
            for (Object arg : versionInfo.arguments.game) {
                if (arg instanceof String) {
                    minecraftArgs.add((String) arg);
                    if (arg.equals("--xuid")) {
                        varArgMap.put("user_type", "msa");
                    }
                } else {
                    /*
                    JMinecraftVersionList.Arguments.ArgValue argv = (JMinecraftVersionList.Arguments.ArgValue) arg;
                    if (argv.values != null) {
                        minecraftArgs.add(argv.values[0]);
                    } else {
                        
                         for (JMinecraftVersionList.Arguments.ArgValue.ArgRules rule : arg.rules) {
                         // rule.action = allow
                         // TODO implement this
                         }
                         
                    }
                    */
                }
            }
        }
        String[] argsFromJson = JSONUtils.insertJSONValueList(
            splitAndFilterEmpty(
                versionInfo.minecraftArguments == null ?
                fromStringArray(minecraftArgs.toArray(new String[0])):
                versionInfo.minecraftArguments,
                profile
            ), varArgMap
        );
        // Tools.dialogOnUiThread(this, "Result args", Arrays.asList(argsFromJson).toString());
        return argsFromJson;
    }

    public static String fromStringArray(String[] strArr) {
        StringBuilder builder = new StringBuilder();
        for (int i = 0; i < strArr.length; i++) {
            if (i > 0) builder.append(" ");
            builder.append(strArr[i]);
        }

        return builder.toString();
    }

    private static String[] splitAndFilterEmpty(String argStr, MinecraftAccount profile) {
        List<String> strList = new ArrayList<String>();
        if(profile.username.startsWith("Demo.")) {
            strList.add("--demo");
        }
        for (String arg : argStr.split(" ")) {
            if (!arg.isEmpty()) {
                strList.add(arg);
            }
        }
        return strList.toArray(new String[0]);
    }

    public static String artifactToPath(DependentLibrary library) {
        if (library.downloads != null &&
            library.downloads.artifact != null &&
            library.downloads.artifact.path != null)
            return library.downloads.artifact.path;
        String[] libInfos = library.name.split(":");
        return libInfos[0].replaceAll("\\.", "/") + "/" + libInfos[1] + "/" + libInfos[2] + "/" + libInfos[1] + "-" + libInfos[2] + ".jar";
    }

/*
    private static String getLWJGL3ClassPath() {
        StringBuilder libStr = new StringBuilder();
        File lwjgl3Folder = new File(Tools.DIR_GAME_NEW, "lwjgl3");
        if (/* info.arguments != null && @lwjgl3Folder.exists()) {
            for (File file: lwjgl3Folder.listFiles()) {
                if (file.getName().endsWith(".jar")) {
                    libStr.append(file.getAbsolutePath() + ":");
                }
            }
            // Remove the ':' at the end
            libStr.setLength(libStr.length() - 1);
        }
        return libStr.toString();
    }
*/
    public static String generateLaunchClassPath(JMinecraftVersionList.Version info) {
        StringBuilder libStr = new StringBuilder(); //versnDir + "/" + version + "/" + version + ".jar:";

        String[] classpath = generateLibClasspath(info);

        // Debug: LWJGL 3 override
        // File lwjgl2Folder = new File(Tools.MAIN_PATH, "lwjgl2");

        /*
         File lwjgl3Folder = new File(Tools.MAIN_PATH, "lwjgl3");
         if (lwjgl3Folder.exists()) {
         for (File file: lwjgl3Folder.listFiles()) {
         if (file.getName().endsWith(".jar")) {
         libStr.append(file.getAbsolutePath() + ":");
         }
         }
         } else if (lwjgl2Folder.exists()) {
         for (File file: lwjgl2Folder.listFiles()) {
         if (file.getName().endsWith(".jar")) {
         libStr.append(file.getAbsolutePath() + ":");
         }
         }
         }
         */

        for (String perJar : classpath) {
            if (!new File(perJar).exists()) {
                System.out.println("Ignored non-exists file: " + perJar);
                continue;
            }
            libStr.append(perJar + ":");
        }
        libStr.append(DIR_HOME_VERSION + "/" + info.id + "/" + info.id + ".jar");

        String legacyResources = prepareLegacyLanguageResources(info);
        if (legacyResources != null) {
            libStr.append(":").append(legacyResources);
        }

        return libStr.toString();
    }

    // Pre-1.6 versions load their language file as a classpath resource
    // named /lang/<code>.lang with a mixed-case code (en_US), and
    // LocaleLanguage does not null-check the stream: a missing file is
    // a NullPointerException that kills the game right after the Mojang
    // splash (Mohamed's 1.5.2 log on build #95). A profile shared with
    // a modern version carries lang:en_us in options.txt, so the old
    // game asks for /lang/en_us.lang, which does not exist in its jar.
    // Extract the jar's lang/ files to a launcher-owned directory with
    // lowercase copies alongside the originals and put that directory
    // last on the classpath, so the jar still wins for exact-case
    // names and only the case-mismatched lookup falls through to us.
    // If options.txt names a language this version does not have at
    // all, seed that name with the en_US content instead of crashing.
    private static String prepareLegacyLanguageResources(JMinecraftVersionList.Version info) {
        if (!"pre-1.6".equals(info.assets) && !"legacy".equals(info.assets)) {
            return null;
        }
        try {
            File jar = new File(DIR_HOME_VERSION + "/" + info.id + "/" + info.id + ".jar");
            if (!jar.isFile()) {
                return null;
            }
            File langDir = new File(DIR_GAME_NEW + "/legacy-resources/lang");
            langDir.mkdirs();
            int extracted = 0;
            byte[] enUs = null;
            java.util.zip.ZipFile zip = new java.util.zip.ZipFile(jar);
            try {
                java.util.Enumeration<? extends java.util.zip.ZipEntry> entries = zip.entries();
                while (entries.hasMoreElements()) {
                    java.util.zip.ZipEntry entry = entries.nextElement();
                    String name = entry.getName();
                    if (entry.isDirectory() || !name.startsWith("lang/")) {
                        continue;
                    }
                    String fileName = name.substring("lang/".length());
                    if (fileName.isEmpty() || fileName.contains("/")) {
                        continue;
                    }
                    byte[] data = readAllBytes(zip.getInputStream(entry));
                    writeAllBytes(new File(langDir, fileName), data);
                    String lower = fileName.toLowerCase(java.util.Locale.ROOT);
                    if (!lower.equals(fileName)) {
                        writeAllBytes(new File(langDir, lower), data);
                    }
                    if (fileName.equalsIgnoreCase("en_US.lang")) {
                        enUs = data;
                    }
                    extracted++;
                }
            } finally {
                zip.close();
            }
            String lang = readOptionsLanguage();
            boolean fallback = false;
            if (lang != null && enUs != null && !new File(langDir, lang + ".lang").isFile()) {
                writeAllBytes(new File(langDir, lang + ".lang"), enUs);
                fallback = true;
            }
            log("[Amethyst] legacy language resources: extracted " + extracted
                + " lang files from " + info.id + ".jar, options lang=" + lang
                + (fallback ? ", seeded en_US fallback for it" : ""));
            return DIR_GAME_NEW + "/legacy-resources";
        } catch (Throwable t) {
            log("[Amethyst] legacy language resources failed (continuing): " + t);
            return null;
        }
    }

    private static String readOptionsLanguage() {
        File options = new File(DIR_GAME_PROFILE, "options.txt");
        if (!options.isFile()) {
            return null;
        }
        try {
            java.io.BufferedReader reader = new java.io.BufferedReader(
                new java.io.InputStreamReader(new FileInputStream(options), "UTF-8"));
            try {
                String line;
                while ((line = reader.readLine()) != null) {
                    if (line.startsWith("lang:")) {
                        String lang = line.substring("lang:".length()).trim();
                        // Only a plain language code may become a file name.
                        if (lang.matches("[A-Za-z0-9_-]+")) {
                            return lang;
                        }
                        return null;
                    }
                }
            } finally {
                reader.close();
            }
        } catch (Throwable t) {
            log("[Amethyst] could not read options.txt language (continuing): " + t);
        }
        return null;
    }

    private static byte[] readAllBytes(InputStream in) throws IOException {
        try {
            java.io.ByteArrayOutputStream out = new java.io.ByteArrayOutputStream();
            byte[] buffer = new byte[8192];
            int read;
            while ((read = in.read(buffer)) != -1) {
                out.write(buffer, 0, read);
            }
            return out.toByteArray();
        } finally {
            in.close();
        }
    }

    private static void writeAllBytes(File file, byte[] data) throws IOException {
        OutputStream out = new BufferedOutputStream(new FileOutputStream(file));
        try {
            out.write(data);
        } finally {
            out.close();
        }
    }
    
    public static void moveInside(String from, String to) {
        File fromFile = new File(from);
        for (File fromInside : fromFile.listFiles()) {
            moveRecursive(fromInside.getAbsolutePath(), to);
        }
        fromFile.delete();
    }

    public static void moveRecursive(String from, String to) {
        moveRecursive(new File(from), new File(to));
    }

    public static void moveRecursive(File from, File to) {
        File toFrom = new File(to, from.getName());
        try {
            if (from.isDirectory()) {
                for (File child : from.listFiles()) {
                    moveRecursive(child, toFrom);
                }
            }
        } finally {
            from.getParentFile().mkdirs();
            from.renameTo(toFrom);
        }
    }

    public static void preProcessLibraries(DependentLibrary[] libraries) {
        // Ignore some libraries since they are unsupported (jinput, text2speech) or unused (LWJGL)
        // Support for text2speech is not planned, so skip it for now.
        for (int i = 0; i < libraries.length; i++) {
            DependentLibrary libItem = libraries[i];
            if (libItem.name.startsWith("com.mojang:text2speech") ||
                //libItem.name.startsWith("net.java.jinput") ||
                libItem.name.startsWith("net.java.dev.jna:platform:") ||
                libItem.name.startsWith("org.lwjgl") ||
                libItem.name.startsWith("tv.twitch")) {
                    libItem._skip = true;
                    continue;
            }

            String[] version = libItem.name.split(":")[2].split("\\.");
            if (libItem.name.startsWith("net.java.dev.jna:jna:")) {
                // Special handling for LabyMod 1.8.9 and Forge 1.12.2(?)
                // we have libjnidispatch 5.13.0 in Frameworks directory
                if (Integer.parseInt(version[0]) >= 5 && Integer.parseInt(version[1]) >= 13) continue;
                //System.out.println("Library " + libItem.name + " has been changed to version 5.13.0");
                
createLibraryInfo(libItem);
                libItem.name = "net.java.dev.jna:jna:5.13.0";
                libItem.downloads.artifact.path = "net/java/dev/jna/jna/5.13.0/jna-5.13.0.jar";
                libItem.downloads.artifact.url = "https://libraries.minecraft.net/net/java/dev/jna/jna/5.13.0/jna-5.13.0.jar";
            } else if (libItem.name.startsWith("org.ow2.asm:asm-all:")) {
                if(Integer.parseInt(version[0]) >= 5) continue;
                //System.out.println("Library " + libItem.name + " has been changed to version 5.0.4");
                createLibraryInfo(libItem);
                libItem.name = "org.ow2.asm:asm-all:5.0.4";
                libItem.url = null;
                libItem.downloads.artifact.path = "org/ow2/asm/asm-all/5.0.4/asm-all-5.0.4.jar";
                libItem.downloads.artifact.sha1 = "e6244859997b3d4237a552669279780876228909";
                libItem.downloads.artifact.url = "https://repo1.maven.org/maven2/org/ow2/asm/asm-all/5.0.4/asm-all-5.0.4.jar";
            }
        }
    }

    private static void createLibraryInfo(DependentLibrary library) {
        if(library.downloads == null || library.downloads.artifact == null)
            library.downloads = new DependentLibrary.LibraryDownloads(new MinecraftLibraryArtifact());
    }

    public static String[] generateLibClasspath(JMinecraftVersionList.Version info) {
        List<String> libDir = new ArrayList<String>();

        preProcessLibraries(info.libraries);
        for (DependentLibrary libItem : info.libraries) {
            if (libItem._skip) continue;
            String fullPath = Tools.DIR_HOME_LIBRARY + "/" + artifactToPath(libItem);
            if (!libDir.contains(fullPath)) {
                libDir.add(fullPath);
            }
        }
        return libDir.toArray(new String[0]);
    }

    public static JMinecraftVersionList.Version getVersionInfo(String versionName) {
        try {
            JMinecraftVersionList.Version customVer = Tools.GLOBAL_GSON.fromJson(read(DIR_HOME_VERSION + "/" + versionName + "/" + versionName + ".json"), JMinecraftVersionList.Version.class);
            if (customVer.inheritsFrom == null || customVer.inheritsFrom.equals(customVer.id)) {
                return customVer;
            } else {
                JMinecraftVersionList.Version inheritsVer = Tools.GLOBAL_GSON.fromJson(read(DIR_HOME_VERSION + "/" + customVer.inheritsFrom + "/" + customVer.inheritsFrom + ".json"), JMinecraftVersionList.Version.class);
                inheritsVer.inheritsFrom = inheritsVer.id;
                
                insertSafety(inheritsVer, customVer,
                             "assetIndex", "assets", "id",
                             "mainClass", "minecraftArguments",
                             "releaseTime", "time", "type"
                             );

                // Go through the libraries, remove the ones overridden by the custom version
                List<DependentLibrary> inheritLibraryList = new ArrayList<>(Arrays.asList(inheritsVer.libraries));
                outer_loop:
                for(DependentLibrary library : customVer.libraries){
                    // Clean libraries overridden by the custom version
                    String libName = library.name.substring(0, library.name.lastIndexOf(":"));

                    for(DependentLibrary inheritLibrary : inheritLibraryList) {
                        String inheritLibName = inheritLibrary.name.substring(0, inheritLibrary.name.lastIndexOf(":"));

                        if(libName.equals(inheritLibName)){
                            System.out.println("Library " + libName + ": Replaced version " +
                                    libName.substring(libName.lastIndexOf(":") + 1) + " with " +
                                    inheritLibName.substring(inheritLibName.lastIndexOf(":") + 1));

                            // Remove the library , superseded by the overriding libs
                            inheritLibraryList.remove(inheritLibrary);
                            continue outer_loop;
                        }
                    }
                }

                // Fuse libraries
                inheritLibraryList.addAll(Arrays.asList(customVer.libraries));
                inheritsVer.libraries = inheritLibraryList.toArray(new DependentLibrary[0]);
                preProcessLibraries(inheritsVer.libraries);

                // Inheriting Minecraft 1.13+ with append custom args
                if (inheritsVer.arguments != null && customVer.arguments != null) {
                    List totalArgList = new ArrayList();
                    totalArgList.addAll(Arrays.asList(inheritsVer.arguments.game));
                    
                    int nskip = 0;
                    for (int i = 0; i < customVer.arguments.game.length; i++) {
                        if (nskip > 0) {
                            nskip--;
                            continue;
                        }
                        
                        Object perCustomArg = customVer.arguments.game[i];
                        if (perCustomArg instanceof String) {
                            String perCustomArgStr = (String) perCustomArg;
                            // Check if there is a duplicate argument on combine
                            if (perCustomArgStr.startsWith("--") && totalArgList.contains(perCustomArgStr)) {
                                perCustomArg = customVer.arguments.game[i + 1];
                                if (perCustomArg instanceof String) {
                                    perCustomArgStr = (String) perCustomArg;
                                    // If the next is argument value, skip it
                                    if (!perCustomArgStr.startsWith("--")) {
                                        nskip++;
                                    }
                                }
                            } else {
                                totalArgList.add(perCustomArgStr);
                            }
                        } else if (!totalArgList.contains(perCustomArg)) {
                            totalArgList.add(perCustomArg);
                        }
                    }

                    inheritsVer.arguments.game = totalArgList.toArray(new Object[0]);
                }

                return inheritsVer;
            }
        } catch (Exception e) {
            throw new RuntimeException(e);
        }
    }

    // Prevent NullPointerException
    private static void insertSafety(JMinecraftVersionList.Version targetVer, JMinecraftVersionList.Version fromVer, String... keyArr) {
        for (String key : keyArr) {
            Object value = null;
            try {
                Field fieldA = fromVer.getClass().getField(key);
                value = fieldA.get(fromVer);
                if (((value instanceof String) && !((String) value).isEmpty()) || value != null) {
                    Field fieldB = targetVer.getClass().getField(key);
                    fieldB.set(targetVer, value);
                }
            } catch (Throwable th) {
                System.err.println("Unable to insert " + key + "=" + value);
                th.printStackTrace();
            }
        }
    }
    
    public static String convertStream(InputStream inputStream) throws IOException {
        return convertStream(inputStream, Charset.forName("UTF-8"));
    }
    
    public static String convertStream(InputStream inputStream, Charset charset) throws IOException {
        String out = "";
        int len;
        byte[] buf = new byte[512];
        while((len = inputStream.read(buf))!=-1) {
            out += new String(buf,0,len,charset);
        }
        return out;
    }

    public static void copy(final InputStream input, final OutputStream output) throws IOException {
        final byte[] buffer = new byte[8192];
        int n = 0;
        while ((n = input.read(buffer)) != -1) {
            output.write(buffer, 0, n);
        }
    }

    public static File lastFileModified(String dir) {
        File fl = new File(dir);

        File[] files = fl.listFiles(new FileFilter() {
                public boolean accept(File file) {
                    return file.isFile();
                }
            });

        long lastMod = Long.MIN_VALUE;
        File choice = null;
        for (File file : files) {
            if (file.lastModified() > lastMod) {
                choice = file;
                lastMod = file.lastModified();
            }
        }

        return choice;
    }

    public static String read(InputStream is) throws IOException {
        String out = "";
        int len;
        byte[] buf = new byte[512];
        while((len = is.read(buf))!=-1) {
            out += new String(buf,0,len);
        }
        return out;
    }

    public static String read(String path) throws IOException {
        return read(new FileInputStream(path));
    }

    public static void write(String path, byte[] content) throws IOException
    {
        File outPath = new File(path);
        outPath.getParentFile().mkdirs();
        outPath.createNewFile();

        BufferedOutputStream fos = new BufferedOutputStream(new FileOutputStream(path));
        fos.write(content, 0, content.length);
        fos.close();
    }

    public static void write(String path, String content) throws IOException {
        write(path, content.getBytes());
    }

}
