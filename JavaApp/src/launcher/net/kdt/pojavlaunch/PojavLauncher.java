package net.kdt.pojavlaunch;

import java.beans.Beans;
import java.io.*;
import java.lang.reflect.Field;
import java.util.*;
import java.util.concurrent.*;

import org.lwjgl.glfw.CallbackBridge;
import org.lwjgl.glfw.GLFW;

import net.kdt.pojavlaunch.uikit.*;
import net.kdt.pojavlaunch.utils.*;
import net.kdt.pojavlaunch.value.*;

public class PojavLauncher {
    private static float currProgress, maxProgress;

    public static void main(String[] args) throws Throwable {
        // Skip calling to com.apple.eawt.Application.nativeInitializeApplicationDelegate()
        Beans.setDesignTime(true);
        try {
            // Some places use macOS-specific code, which is unavailable on iOS
            // In this case, try to get it to use Linux-specific code instead.
            com.apple.eawt.Application.getApplication();
            Class clazz = Class.forName("com.apple.eawt.Application");
            Field field = clazz.getDeclaredField("sApplication");
            field.setAccessible(true);
            field.set(null, null);
            sun.font.FontUtilities.isLinux = true;
            System.setProperty("java.util.prefs.PreferencesFactory", "java.util.prefs.FileSystemPreferencesFactory");
        } catch (Throwable th) {
            // Not on JRE8, ignore exception
            //Tools.showError(th);
        }

        Thread.currentThread().setUncaughtExceptionHandler(new Thread.UncaughtExceptionHandler() {

            public void uncaughtException(Thread t, Throwable th) {
                th.printStackTrace();
                System.exit(1);
            }
        });

        try {
            // Try to initialize Caciocavallo17
            Class.forName("com.github.caciocavallosilano.cacio.ctc.CTCPreloadClassLoader");
        } catch (ClassNotFoundException e) {}

        if (args[0].equals("-jar")) {
            UIKit.callback_JavaGUIViewController_launchJarFile(args[1], Arrays.copyOfRange(args, 2, args.length));
        } else {
            launchMinecraft(args);
        }
    }

    public static void launchMinecraft(String[] args) throws Throwable {
        // Args for Spiral Knights
        System.setProperty("appdir", "./spiral");
        System.setProperty("resource_dir", "./spiral/rsrc");

        String sizeStr = System.getProperty("cacio.managed.screensize");
        System.setProperty("glfw.windowSize", sizeStr);

        // Setup Forge splash.properties
        File forgeSplashFile = new File(Tools.DIR_GAME_NEW, "config/splash.properties");
        if (System.getProperty("pojav.internal.keepForgeSplash") == null) {
            forgeSplashFile.getParentFile().mkdir();
            if (forgeSplashFile.exists()) {
                Tools.write(forgeSplashFile.getAbsolutePath(), Tools.read(forgeSplashFile.getAbsolutePath().replace("enabled=true", "enabled=false")));
            } else {
                Tools.write(forgeSplashFile.getAbsolutePath(), "enabled=false");
            }
        }

        System.setProperty("org.lwjgl.vulkan.libname", System.getProperty("ame.vulkan.libpath", "libMoltenVK.dylib"));

        installGlGetIntegervWrapper();

        MinecraftAccount account = MinecraftAccount.load(args[0]);
        JMinecraftVersionList.Version version = Tools.getVersionInfo(args[1]);
        System.out.println("Launching Minecraft " + version.id);
        String configPath;
        if (version.logging != null) {
            if (version.logging.client.file.id.equals("client-1.12.xml")) {
                configPath = Tools.DIR_BUNDLE + "/log4j-rce-patch-1.12.xml";
            } else if (version.logging.client.file.id.equals("client-1.7.xml")) {
                configPath = Tools.DIR_BUNDLE + "/log4j-rce-patch-1.7.xml";
            } else {
                configPath = Tools.DIR_GAME_NEW + "/" + version.logging.client.file.id;
            }
            if (!new File(configPath).isFile()) {
                // missing config makes log4j go silent
                String fallback = System.getProperty("amethyst.log4jConfig");
                if (fallback != null) configPath = fallback;
            }
            System.setProperty("log4j.configurationFile", configPath);
        }

        Tools.launchMinecraft(account, version);
    }

    // Minecraft sizes its texture atlas from glGetIntegerv(GL_MAX_TEXTURE_SIZE), and a driver that
    // answers nothing leaves the game with a negative atlas size and StitcherException "Unable to
    // fit". Wrapping the function pointer LWJGL hands the game fixes the value at the last point we
    // own and logs every call, so a device log shows whether this is the path the game uses.
    private static void installGlGetIntegervWrapper() {
        final long address = glWrapperAddress();
        try {
            Class<?> glClass = Class.forName("org.lwjgl.opengl.GL");
            Object provider = glClass.getMethod("getFunctionProvider").invoke(null);
            if (provider instanceof org.lwjgl.system.FunctionProvider) {
                org.lwjgl.system.FunctionProvider base = (org.lwjgl.system.FunctionProvider) provider;
                System.out.println("[AmethystGL] provider glGetIntegerv was 0x"
                        + Long.toHexString(base.getFunctionAddress("glGetIntegerv")));
            }
            // This LWJGL has no GL.setFunctionProvider, so the hook that matters is native: rebind
            // dlsym inside liblwjgl before the game builds its GL function table.
            org.lwjgl.sdl.SDL3Bridge.nativeInstallGlGetIntegervHook();
            System.out.println("[AmethystGL] native dlsym hook for glGetIntegerv requested, wrapper 0x"
                    + Long.toHexString(address));
            if (address == 0L) {
                System.out.println("[AmethystGL] no wrapper address, provider swap skipped");
                return;
            }
            if (!(provider instanceof org.lwjgl.system.FunctionProvider)) {
                return;
            }
            final org.lwjgl.system.FunctionProvider base = (org.lwjgl.system.FunctionProvider) provider;
            org.lwjgl.system.FunctionProvider wrapper = new org.lwjgl.system.FunctionProvider() {
                @Override
                public long getFunctionAddress(CharSequence name) {
                    if ("glGetIntegerv".contentEquals(name) || "glGetInteger".contentEquals(name)) {
                        return address;
                    }
                    return base.getFunctionAddress(name);
                }

                @Override
                public long getFunctionAddress(java.nio.ByteBuffer name) {
                    return base.getFunctionAddress(name);
                }
            };
            try {
                glClass.getMethod("setFunctionProvider", org.lwjgl.system.FunctionProvider.class).invoke(null, wrapper);
                System.out.println("[AmethystGL] glGetIntegerv wrapper installed at 0x" + Long.toHexString(address));
            } catch (NoSuchMethodException missing) {
                System.out.println("[AmethystGL] this LWJGL has no setFunctionProvider, relying on the native dlsym hook");
            }
        } catch (Throwable t) {
            System.out.println("[AmethystGL] glGetIntegerv wrapper setup failed: " + t);
        }
    }

    // The native side publishes the wrapper address through the environment when the image loads,
    // because JNI name-based binding for this class did not resolve on device.
    private static long glWrapperAddress() {
        String raw = System.getenv("AME_GL_GETINTEGERV_WRAPPER");
        if (raw == null || raw.isEmpty()) {
            return 0L;
        }
        try {
            return Long.decode(raw);
        } catch (NumberFormatException e) {
            System.out.println("[AmethystGL] unreadable wrapper address: " + raw);
            return 0L;
        }
    }
}
