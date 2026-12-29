package org.lwjgl.sdl;

import org.lwjgl.system.FunctionProvider;
import org.lwjgl.system.JNI;
import org.lwjgl.system.MemoryStack;
import org.lwjgl.system.MemoryUtil;

import java.nio.ByteBuffer;
import java.nio.IntBuffer;
import java.util.HashMap;
import java.util.Map;

final class SDL3GLContext {
    private SDL3GLContext() {
    }

    private static final int EGL_NONE = 0x3038;
    private static final int EGL_RED_SIZE = 0x3024;
    private static final int EGL_GREEN_SIZE = 0x3023;
    private static final int EGL_BLUE_SIZE = 0x3022;
    private static final int EGL_ALPHA_SIZE = 0x3021;
    private static final int EGL_DEPTH_SIZE = 0x3025;
    private static final int EGL_STENCIL_SIZE = 0x3026;
    private static final int EGL_SURFACE_TYPE = 0x3033;
    private static final int EGL_RENDERABLE_TYPE = 0x3040;
    private static final int EGL_WINDOW_BIT = 0x0004;
    private static final int EGL_PBUFFER_BIT = 0x0001;
    private static final int EGL_OPENGL_BIT = 0x0008;
    private static final int EGL_OPENGL_API = 0x30A2;
    private static final int EGL_WIDTH = 0x3057;
    private static final int EGL_HEIGHT = 0x3056;
    private static final int EGL_CONTEXT_MAJOR_VERSION = 0x3098;
    private static final int EGL_CONTEXT_MINOR_VERSION = 0x30FB;
    private static final int EGL_CONTEXT_OPENGL_PROFILE_MASK = 0x30FD;
    private static final int EGL_CONTEXT_FLAGS = 0x30FC;

    private static final long SDL_WINDOW_OPENGL = 0x2L;
    private static final long SDL_WINDOW_VULKAN = 0x10000000L;
    private static final long SDL_WINDOW_METAL = 0x20000000L;
    private static final long SDL_WINDOW_HIGH_PIXEL_DENSITY = 0x2000L;
    private static final int SIZE_CHECK_EVERY = 15;

    // what minecraft asked for through SDL_GL_SetAttribute, -1 is not set
    private static final int[] attrs = new int[32];

    static {
        resetAttrs();
    }

    private static final Object lock = new Object();
    private static final Map<Long, Win> windows = new HashMap<>();
    private static final Map<Long, Ctx> contexts = new HashMap<>();
    // {window, context} that are current on the calling thread
    private static final ThreadLocal<long[]> current = new ThreadLocal<long[]>() {
        @Override
        protected long[] initialValue() {
            return new long[2];
        }
    };

    private static boolean eglReady;
    private static boolean eglFailed;
    private static long dpy;
    private static int swapInterval = 1;
    private static int swaps;

    private static long fnGetCurrentContext;
    private static long fnGetDisplay, fnInitialize, fnBindAPI, fnChooseConfig, fnCreateContext, fnDestroyContext;
    private static long fnCreatePlatformWindowSurface, fnDestroySurface, fnMakeCurrent, fnSwapBuffers, fnSwapInterval, fnGetError;

    private static final class Win {
        long window;
        long view;
        long layer;
        long surface;
        long surfaceConfig;
        int w;
        int h;
    }

    private static final class Ctx {
        long egl;
        long config;
        long window;
        boolean zink;
    }

    // ---------- switches ----------

    static boolean active() {
        return zink() || mobilegl();
    }

    // Limit this to the bundled driver. Preserve custom library paths and SDL overrides.
    static final boolean BUNDLED_MOBILEGL = SDL3Config.GL_MOBILEGL && !SDL3Config.GL_SDL_PROC
            && "libMobileGL.dylib".equals(System.getProperty("org.lwjgl.opengl.libname"));
    static native boolean nativeLoadMobileGL();
    static native long nativeMobileGLProc(long name);

    private static boolean mobilegl() {
        if (!SDL3Config.GL_MOBILEGL || eglFailed) {
            return false;
        }
        try {
            String lib = System.getProperty("org.lwjgl.opengl.libname");
            if (lib == null) return false;
            String l = lib.toLowerCase();
            return l.contains("mobilegl") && !l.contains("mobileglues");
        } catch (Throwable t) {
            return false;
        }
    }

    private static boolean zinkChecked;
    private static boolean zinkSelected;
    private static boolean zinkFailed;
    // last zink context made current anywhere, so a second thread can pick it up before it draws
    private static long lastZinkContext;
    private static long lastZinkWindow;
    private static String lastMakeCurrent;

    // libOSMesa renders through Mesa's zink driver, it has no EGL and no view of its own
    static boolean zink() {
        if (!zinkChecked) {
            zinkChecked = true;
            try {
                String lib = System.getProperty("org.lwjgl.opengl.libname");
                zinkSelected = lib != null && lib.toLowerCase().contains("osmesa");
            } catch (Throwable t) {
                zinkSelected = false;
            }
            if (zinkSelected) {
                SDL3GL.once("zink", "the gl renderer is Zink, the context comes from libOSMesa instead of SDL");
            }
            if (!zinkSelected) {
                // the game wants OpenGL and the renderer is a Vulkan driver, so the launcher asked for the OSMesa bridge
                String fromZink = null;
                try {
                    fromZink = System.getenv("AME_GL_FROM_ZINK");
                } catch (Throwable ignored) {
                }
                if (fromZink != null && fromZink.equals("1")) {
                    zinkSelected = true;
                    SDL3GL.once("zink.forgl", "the game wants OpenGL on a Vulkan driver, serving the context from Zink");
                }
            }
        }
        return zinkSelected && !zinkFailed;
    }

    // the launcher sets AME_GRAPHICS_BACKEND when the game will run on a Vulkan driver. a vulkan run
    // must never ask SDL for a GL window or a GL context: the failed attempt leaves a second SDL
    // window and view behind, and that view fights with the metal view the vulkan surface is made from
    private static Boolean vulkanBackend;

    static boolean vulkan() {
        if (vulkanBackend == null) {
            String v = null;
            try {
                v = System.getenv("AME_GAME_GRAPHICS_API");
            } catch (Throwable ignored) {
            }
            vulkanBackend = v != null && v.toLowerCase().contains("vulkan");
        }
        return vulkanBackend;
    }

    // ---------- window creation ----------

    // OPENGL windows become METAL ones, the metal layer is what MobileGL draws into.
    // Zink needs the opposite: a plain window, because SDL's own GL and metal views would cover the layer zink draws into.
    static long windowFlags(long flags) {
        // a Vulkan window without high pixel density gets a swapchain in
        // window points (956x440 on a 2868x1320 screen), not pixels
        if ((flags & SDL_WINDOW_VULKAN) != 0L) {
            return flags | SDL_WINDOW_HIGH_PIXEL_DENSITY;
        }
        if ((flags & SDL_WINDOW_OPENGL) == 0L) {
            return flags;
        }
        if (vulkan()) {
            SDL3GL.once("window.vulkan", "window asked for SDL_WINDOW_OPENGL, creating it as a plain window for Vulkan");
            return (flags & ~SDL_WINDOW_OPENGL) | SDL_WINDOW_HIGH_PIXEL_DENSITY;
        }
        if (zink()) {
            SDL3GL.once("window.zink", "window asked for SDL_WINDOW_OPENGL, creating it as a plain window for Zink");
            return (flags & ~SDL_WINDOW_OPENGL) | SDL_WINDOW_HIGH_PIXEL_DENSITY;
        }
        if (mobilegl()) {
            SDL3GL.once("window.flags", "window asked for SDL_WINDOW_OPENGL, creating it as SDL_WINDOW_METAL for MobileGL");
            return (flags & ~SDL_WINDOW_OPENGL) | SDL_WINDOW_METAL | SDL_WINDOW_HIGH_PIXEL_DENSITY;
        }
        return flags;
    }

    static void windowProps(int props) {
        if (props == 0) {
            return;
        }
        try {
            long flags = SDLProperties.SDL_GetNumberProperty(props, SDLVideo.SDL_PROP_WINDOW_CREATE_FLAGS_NUMBER, 0L);
            boolean vulkan = SDLProperties.SDL_GetBooleanProperty(props, SDLVideo.SDL_PROP_WINDOW_CREATE_VULKAN_BOOLEAN, false)
                || (flags & SDL_WINDOW_VULKAN) != 0L;
            if (vulkan) {
                SDLProperties.SDL_SetBooleanProperty(props, SDLVideo.SDL_PROP_WINDOW_CREATE_HIGH_PIXEL_DENSITY_BOOLEAN, true);
                return;
            }
            if (!active()) {
                return;
            }
            boolean gl = SDLProperties.SDL_GetBooleanProperty(props, SDLVideo.SDL_PROP_WINDOW_CREATE_OPENGL_BOOLEAN, false)
                || (flags & SDL_WINDOW_OPENGL) != 0L;
            if (!gl) {
                return;
            }
            if (zink()) {
                SDL3GL.once("window.props.zink", "window properties asked for opengl, creating it as a plain window for Zink");
                SDLProperties.SDL_SetBooleanProperty(props, SDLVideo.SDL_PROP_WINDOW_CREATE_OPENGL_BOOLEAN, false);
                SDLProperties.SDL_SetBooleanProperty(props, SDLVideo.SDL_PROP_WINDOW_CREATE_METAL_BOOLEAN, false);
                SDLProperties.SDL_SetBooleanProperty(props, SDLVideo.SDL_PROP_WINDOW_CREATE_HIGH_PIXEL_DENSITY_BOOLEAN, true);
                if (flags != 0L) {
                    SDLProperties.SDL_SetNumberProperty(props, SDLVideo.SDL_PROP_WINDOW_CREATE_FLAGS_NUMBER, flags & ~SDL_WINDOW_OPENGL);
                }
                return;
            }
            SDL3GL.once("window.props", "window properties asked for opengl, creating it as metal for MobileGL");
            SDLProperties.SDL_SetBooleanProperty(props, SDLVideo.SDL_PROP_WINDOW_CREATE_OPENGL_BOOLEAN, false);
            SDLProperties.SDL_SetBooleanProperty(props, SDLVideo.SDL_PROP_WINDOW_CREATE_METAL_BOOLEAN, true);
            SDLProperties.SDL_SetBooleanProperty(props, SDLVideo.SDL_PROP_WINDOW_CREATE_HIGH_PIXEL_DENSITY_BOOLEAN, true);
            if (flags != 0L) {
                SDLProperties.SDL_SetNumberProperty(props, SDLVideo.SDL_PROP_WINDOW_CREATE_FLAGS_NUMBER, flags & ~SDL_WINDOW_OPENGL);
            }
        } catch (Throwable t) {
            SDL3Bridge.warn("could not switch window properties to metal: " + t);
        }
    }

    // ---------- attributes ----------

    private static void resetAttrs() {
        for (int i = 0; i < attrs.length; i++) {
            attrs[i] = -1;
        }
    }

    static void setAttribute(int attr, int value) {
        if (attr >= 0 && attr < attrs.length) {
            attrs[attr] = value;
        }
    }

    static void resetAttributes() {
        resetAttrs();
    }

    private static int attr(int attr, int fallback) {
        int v = attrs[attr];
        return v < 0 ? fallback : v;
    }

    // ---------- EGL ----------

    private static boolean ensureEgl() {
        if (eglReady) {
            return true;
        }
        if (eglFailed) {
            return false;
        }
        FunctionProvider p = BUNDLED_MOBILEGL
                ? name -> nativeMobileGLProc(MemoryUtil.memAddress(name))
                : SDL3GL.provider();
        if (p == null) {
            return fail("the LWJGL gl library isn't loaded, can't find MobileGL's EGL");
        }
        if (BUNDLED_MOBILEGL) fnGetCurrentContext = p.getFunctionAddress("eglGetCurrentContext");
        fnGetDisplay = p.getFunctionAddress("eglGetDisplay");
        fnInitialize = p.getFunctionAddress("eglInitialize");
        fnBindAPI = p.getFunctionAddress("eglBindAPI");
        fnChooseConfig = p.getFunctionAddress("eglChooseConfig");
        fnCreateContext = p.getFunctionAddress("eglCreateContext");
        fnDestroyContext = p.getFunctionAddress("eglDestroyContext");
        fnCreatePlatformWindowSurface = p.getFunctionAddress("eglCreatePlatformWindowSurface");
        fnDestroySurface = p.getFunctionAddress("eglDestroySurface");
        fnMakeCurrent = p.getFunctionAddress("eglMakeCurrent");
        fnSwapBuffers = p.getFunctionAddress("eglSwapBuffers");
        fnSwapInterval = p.getFunctionAddress("eglSwapInterval");
        fnGetError = p.getFunctionAddress("eglGetError");
        if (fnGetDisplay == 0L || fnInitialize == 0L || fnBindAPI == 0L || fnChooseConfig == 0L || fnCreateContext == 0L
            || fnDestroyContext == 0L || fnCreatePlatformWindowSurface == 0L || fnDestroySurface == 0L
            || fnMakeCurrent == 0L || fnSwapBuffers == 0L || fnSwapInterval == 0L || fnGetError == 0L) {
            return fail("libMobileGL doesn't export the EGL functions that are needed");
        }
        long display = JNI.invokePP(0L, fnGetDisplay);
        if (display == 0L) {
            return fail("eglGetDisplay returned no display");
        }
        if (JNI.invokePPPI(display, 0L, 0L, fnInitialize) == 0) {
            return fail("eglInitialize failed, egl error 0x" + Integer.toHexString(JNI.invokeI(fnGetError)));
        }
        dpy = display;
        eglReady = true;
        SDL3GL.once("egl.ready", "MobileGL EGL display is up");
        return true;
    }

    private static boolean fail(String why) {
        eglFailed = true;
        SDL3Bridge.warn("MobileGL EGL bridge off: " + why);
        return false;
    }

    private static String eglError() {
        try {
            return "egl error 0x" + Integer.toHexString(JNI.invokeI(fnGetError));
        } catch (Throwable t) {
            return "egl error unknown";
        }
    }

    private static long chooseConfig() {
        int alpha = attr(SDLVideo.SDL_GL_ALPHA_SIZE, 8);
        int depth = attr(SDLVideo.SDL_GL_DEPTH_SIZE, 24);
        int stencil = attr(SDLVideo.SDL_GL_STENCIL_SIZE, 8);
        // wanted first, then looser if MobileGL has no such config
        int[][] tries = {{alpha, depth, stencil}, {alpha, 0, 0}, {0, 0, 0}};
        for (int[] t : tries) {
            long config = chooseConfig(t[0], t[1], t[2]);
            if (config != 0L) {
                return config;
            }
        }
        return 0L;
    }

    private static long chooseConfig(int alpha, int depth, int stencil) {
        try (MemoryStack stack = MemoryStack.stackPush()) {
            IntBuffer list = stack.mallocInt(17);
            list.put(EGL_RED_SIZE).put(8).put(EGL_GREEN_SIZE).put(8).put(EGL_BLUE_SIZE).put(8)
                .put(EGL_ALPHA_SIZE).put(Math.max(alpha, 0))
                .put(EGL_DEPTH_SIZE).put(Math.max(depth, 0))
                .put(EGL_STENCIL_SIZE).put(Math.max(stencil, 0))
                .put(EGL_SURFACE_TYPE).put(EGL_WINDOW_BIT | EGL_PBUFFER_BIT)
                .put(EGL_RENDERABLE_TYPE).put(EGL_OPENGL_BIT)
                .put(EGL_NONE).flip();
            java.nio.ByteBuffer configs = stack.malloc(8);
            IntBuffer count = stack.mallocInt(1);
            JNI.invokeI(EGL_OPENGL_API, fnBindAPI);
            int ok = JNI.invokePPPPI(dpy, MemoryUtil.memAddress(list), MemoryUtil.memAddress(configs), 1,
                MemoryUtil.memAddress(count), fnChooseConfig);
            if (ok == 0 || count.get(0) < 1) {
                return 0L;
            }
            return MemoryUtil.memGetAddress(MemoryUtil.memAddress(configs));
        }
    }

    // ---------- windows and surfaces ----------

    private static Win window(long window) {
        Win w = windows.get(window);
        if (w != null) {
            return w;
        }
        long view = SDLMetal.SDL_Metal_CreateView(window);
        if (view == 0L) {
            SDL3Bridge.warn("SDL_Metal_CreateView failed for the gl window: " + SDL3Bridge.lastError());
            return null;
        }
        long layer = SDLMetal.SDL_Metal_GetLayer(view);
        if (layer == 0L) {
            SDL3Bridge.warn("SDL_Metal_GetLayer returned no layer");
            SDLMetal.SDL_Metal_DestroyView(view);
            return null;
        }
        w = new Win();
        w.window = window;
        w.view = view;
        w.layer = layer;
        windows.put(window, w);
        SDL3GL.once("window.layer", "gl window 0x" + Long.toHexString(window) + " has metal layer 0x" + Long.toHexString(layer));
        return w;
    }

    private static void windowSize(Win w) {
        try (MemoryStack stack = MemoryStack.stackPush()) {
            IntBuffer size = stack.mallocInt(2);
            if (SDLVideo.rawWindowSizeInPixels(w.window, MemoryUtil.memAddress(size), MemoryUtil.memAddress(size) + 4L)) {
                w.w = Math.max(1, SDL3Bridge.scalePixels(size.get(0)));
                w.h = Math.max(1, SDL3Bridge.scalePixels(size.get(1)));
                return;
            }
        }
        if (w.w <= 0) {
            w.w = 1;
            w.h = 1;
        }
    }

    private static long createSurface(Win w, long config) {
        try (MemoryStack stack = MemoryStack.stackPush()) {
            java.nio.LongBuffer list = stack.mallocLong(5);
            list.put(EGL_WIDTH).put(w.w).put(EGL_HEIGHT).put(w.h).put(EGL_NONE).flip();
            return JNI.invokePPPPP(dpy, config, w.layer, MemoryUtil.memAddress(list), fnCreatePlatformWindowSurface);
        }
    }

    private static boolean ensureSurface(Win w, long config) {
        if (w.surface != 0L) {
            return true;
        }
        windowSize(w);
        long surface = createSurface(w, config);
        if (surface == 0L) {
            SDL3Bridge.warn("eglCreatePlatformWindowSurface failed for " + w.w + "x" + w.h + ": " + eglError());
            return false;
        }
        w.surface = surface;
        w.surfaceConfig = config;
        SDL3GL.once("surface", "gl surface created " + w.w + "x" + w.h);
        syncLayer(w);
        return true;
    }

    private static void destroyWindow(Win w) {
        if (w.surface != 0L) {
            JNI.invokePPI(dpy, w.surface, fnDestroySurface);
            w.surface = 0L;
        }
        if (w.view != 0L) {
            SDLMetal.SDL_Metal_DestroyView(w.view);
            w.view = 0L;
        }
        windows.remove(w.window);
    }

    private static boolean layerSizingBroken;

    private static native void nativeSetDrawableSize(long layer, int w, int h);

    private static native long nativeZinkCreate(long share);
    private static native void nativeZinkEnsureCurrent();
    private static native void nativeZinkReleaseCurrent();
    private static native boolean nativeZinkMakeCurrent(long context);
    private static native boolean nativeZinkSwap();
    private static native void nativeZinkDestroy(long context);
    private static native long nativeZinkProc(long name);
    private static native boolean nativeZinkExtensionSupported(long name);
    private static native String nativeZinkInfo();

    // GL lookups have to come from libOSMesa, SDL only knows the EAGL context it made itself
    static long zinkProc(long namePtr) {
        if (namePtr == 0L || !zink()) {
            return 0L;
        }
        try {
            ensureCurrent();
            return nativeZinkProc(namePtr);
        } catch (Throwable t) {
            SDL3GL.once("zink.proc", "gl lookups through zink are off: " + t);
            return 0L;
        }
    }

    // null when this isn't zink, so the caller can fall back to SDL
    static Boolean extensionSupported(long namePtr) {
        if (namePtr == 0L || !zink()) {
            return null;
        }
        try {
            return nativeZinkExtensionSupported(namePtr) ? Boolean.TRUE : Boolean.FALSE;
        } catch (Throwable t) {
            return null;
        }
    }

    // SDL answers attributes for the context it created, zink's context is ours, so echo what the game asked for
    static boolean getAttribute(int attribute, long out) {
        if (out == 0L) {
            return false;
        }
        int value = attribute >= 0 && attribute < attrs.length ? attrs[attribute] : -1;
        if (value < 0) {
            switch (attribute) {
                case SDLVideo.SDL_GL_RED_SIZE:
                case SDLVideo.SDL_GL_GREEN_SIZE:
                case SDLVideo.SDL_GL_BLUE_SIZE:
                    value = 8;
                    break;
                case SDLVideo.SDL_GL_ALPHA_SIZE:
                    value = 8;
                    break;
                case SDLVideo.SDL_GL_DEPTH_SIZE:
                    value = 24;
                    break;
                case SDLVideo.SDL_GL_STENCIL_SIZE:
                    value = 8;
                    break;
                case SDLVideo.SDL_GL_DOUBLEBUFFER:
                    value = 1;
                    break;
                default:
                    return false;
            }
        }
        MemoryUtil.memPutInt(out, value);
        return true;
    }

    private static void syncLayer(Win w) {
        if (layerSizingBroken) {
            return;
        }
        windowSize(w);
        try {
            nativeSetDrawableSize(w.layer, w.w, w.h);
        } catch (UnsatisfiedLinkError e) {
            layerSizingBroken = true;
            SDL3Bridge.warn("the resolution setting can't be applied to the gl layer, sdl3_gl_layer.m isn't in the build");
        } catch (Throwable t) {
            layerSizingBroken = true;
            SDL3Bridge.warn("layer sizing failed: " + t);
        }
    }

    // ---------- SDL_GL_* ----------

    static long createContext(long window) {
        synchronized (lock) {
            if (zink()) {
                return createZinkContext(window);
            }
            if (!ensureEgl()) {
                setError("MobileGL EGL is not available");
                return 0L;
            }
            Win w = window(window);
            if (w == null) {
                setError("could not make a metal layer for the gl window");
                return 0L;
            }
            long config = chooseConfig();
            if (config == 0L) {
                setError("MobileGL has no matching EGL config");
                SDL3Bridge.warn("eglChooseConfig found nothing, " + eglError());
                return 0L;
            }

            // MobileGL is opengl 4.6 whatever minecraft asks for (it asks 3.3), so the context is made as 4.6.
            // iris and sodium look at what they get, not what was requested
            int askedMajor = attr(SDLVideo.SDL_GL_CONTEXT_MAJOR_VERSION, 0);
            int askedMinor = attr(SDLVideo.SDL_GL_CONTEXT_MINOR_VERSION, 0);
            int major = Math.max(4, askedMajor);
            int minor = askedMajor > 4 || (askedMajor == 4 && askedMinor > 6) ? askedMinor : 6;
            int profile = attr(SDLVideo.SDL_GL_CONTEXT_PROFILE_MASK, 1);
            int flags = attr(SDLVideo.SDL_GL_CONTEXT_FLAGS, 0);
            long share = 0L;
            long[] cur = current.get();
            if (attr(SDLVideo.SDL_GL_SHARE_WITH_CURRENT_CONTEXT, 0) == 1 && cur[1] != 0L) {
                share = cur[1];
            }

            long egl;
            try (MemoryStack stack = MemoryStack.stackPush()) {
                IntBuffer list = stack.mallocInt(9);
                list.put(EGL_CONTEXT_MAJOR_VERSION).put(major).put(EGL_CONTEXT_MINOR_VERSION).put(minor);
                if (profile == 1 || profile == 2) {
                    list.put(EGL_CONTEXT_OPENGL_PROFILE_MASK).put(profile);
                }
                if (flags > 0) {
                    list.put(EGL_CONTEXT_FLAGS).put(flags);
                }
                list.put(EGL_NONE).flip();
                JNI.invokeI(EGL_OPENGL_API, fnBindAPI);
                egl = JNI.invokePPPPP(dpy, config, share, MemoryUtil.memAddress(list), fnCreateContext);
            }
            if (egl == 0L) {
                setError("eglCreateContext failed for OpenGL " + major + "." + minor);
                SDL3Bridge.warn("eglCreateContext " + major + "." + minor + " profile=" + profile + " failed, " + eglError());
                dropIfUnused(w);
                return 0L;
            }

            Ctx c = new Ctx();
            c.egl = egl;
            c.config = config;
            c.window = window;
            contexts.put(egl, c);

            if (!ensureSurface(w, config) || JNI.invokePPPPI(dpy, w.surface, w.surface, egl, fnMakeCurrent) == 0) {
                SDL3Bridge.warn("could not make the new gl context current, " + eglError());
                setError("could not make the MobileGL context current");
                contexts.remove(egl);
                JNI.invokePPI(dpy, egl, fnDestroyContext);
                dropIfUnused(w);
                return 0L;
            }
            cur[0] = window;
            cur[1] = egl;
            SDL3GL.once("egl.context", "MobileGL context created: OpenGL " + major + "." + minor + " (minecraft asked " + askedMajor + "." + askedMinor + ") profile=" + profile
                + " share=" + (share != 0L) + " egl=0x" + Long.toHexString(egl));
            return egl;
        }
    }

    // zink has no config to choose and no surface to make: the osmesa bridge owns both
    private static long createZinkContext(long window) {
        long context;
        try {
            context = nativeZinkCreate(0L);
        } catch (Throwable t) {
            zinkFailed = true;
            SDL3Bridge.warn("zink context creation failed: " + t);
            setError("Zink is not available");
            return 0L;
        }
        if (context == 0L) {
            zinkFailed = true;
            SDL3Bridge.warn("zink: nativeZinkCreate returned no context");
            setError("could not create a Zink context");
            return 0L;
        }

        Ctx c = new Ctx();
        c.egl = context;
        c.window = window;
        c.zink = true;
        contexts.put(context, c);

        if (!nativeZinkMakeCurrent(context)) {
            SDL3Bridge.warn("zink: could not make the new context current");
            contexts.remove(context);
            nativeZinkDestroy(context);
            setError("could not make the Zink context current");
            return 0L;
        }

        long[] cur = current.get();
        cur[0] = window;
        cur[1] = context;
        lastZinkContext = context;
        lastZinkWindow = window;
        SDL3Bridge.warn("[SDL3 GL] zink context 0x" + Long.toHexString(context) + " current on " + threadName()
            + " for window 0x" + Long.toHexString(window) + ": " + zinkInfo()
            + " (minecraft asked " + attr(SDLVideo.SDL_GL_CONTEXT_MAJOR_VERSION, 0) + "." + attr(SDLVideo.SDL_GL_CONTEXT_MINOR_VERSION, 0) + ")");
        return context;
    }

    private static String zinkInfo() {
        try {
            String info = nativeZinkInfo();
            return info == null ? "no GL version" : info;
        } catch (Throwable t) {
            return "no GL version";
        }
    }

    static boolean makeCurrent(long window, long context) {
        synchronized (lock) {
            long[] cur = current.get();
            if (context == 0L) {
                if (zink()) {
                    // osmesa has nothing to unbind: it keeps one context per thread and the game
                    // has exactly one. minecraft clears the context around the window swap (the
                    // second SDL_CreateWindow reuses our window and the destroy is skipped) and the
                    // render thread keeps drawing straight after, so dropping it here left every
                    // later gl call on that thread without a context: glMapBufferRange returned
                    // NULL and the game died in RenderSystem.initRenderer. keep it applied.
                    if (lastZinkContext != 0L) {
                        cur[0] = lastZinkWindow;
                        cur[1] = lastZinkContext;
                    }
                    String cleared = "clear/" + threadName();
                    if (!cleared.equals(lastMakeCurrent)) {
                        lastMakeCurrent = cleared;
                        SDL3Bridge.warn("[SDL3 GL] SDL_GL_MakeCurrent(window, NULL) on " + threadName()
                            + ": the zink context stays current, osmesa has nothing to unbind");
                    }
                    return true;
                }
                if (!ensureEgl()) {
                    return false;
                }
                JNI.invokePPPPI(dpy, 0L, 0L, 0L, fnMakeCurrent);
                cur[0] = 0L;
                cur[1] = 0L;
                return true;
            }
            Ctx c = contexts.get(context);
            if (c == null) {
                setError("not a context created through MobileGL");
                return false;
            }
            if (c.zink) {
                long target = window != 0L ? window : c.window;
                if (!nativeZinkMakeCurrent(context)) {
                    setError("could not make the Zink context current");
                    return false;
                }
                cur[0] = target;
                cur[1] = context;
                lastZinkContext = context;
                lastZinkWindow = target;
                String made = Long.toHexString(target) + "/" + Long.toHexString(context) + "/" + threadName();
                if (!made.equals(lastMakeCurrent)) {
                    lastMakeCurrent = made;
                    SDL3Bridge.warn("[SDL3 GL] SDL_GL_MakeCurrent window 0x" + Long.toHexString(target)
                        + " context 0x" + Long.toHexString(context) + " on " + threadName());
                }
                return true;
            }
            long target = window != 0L ? window : c.window;
            Win w = window(target);
            if (w == null || !ensureSurface(w, c.config)) {
                setError("no gl surface for the window");
                return false;
            }
            // LWJGL can drop the current EGL context without updating our thread-local pair.
            if (cur[1] == context && cur[0] == target &&
                    (!BUNDLED_MOBILEGL || (fnGetCurrentContext != 0 && JNI.invokeP(fnGetCurrentContext) == context))) {
                return true;
            }
            if (JNI.invokePPPPI(dpy, w.surface, w.surface, context, fnMakeCurrent) == 0) {
                setError("eglMakeCurrent failed");
                SDL3Bridge.warn("eglMakeCurrent failed, " + eglError());
                return false;
            }
            cur[0] = target;
            cur[1] = context;
            return true;
        }
    }

    // minecraft tracks "the context is current" in static fields, so a thread that never called
    // SDL_GL_MakeCurrent still draws on it; osmesa has to apply the context on that thread first
    static void ensureCurrent() {
        if (!zink() || lastZinkContext == 0L) {
            return;
        }
        nativeZinkEnsureCurrent();
    }

    static boolean swap(long window) {
        if (zink()) {
            ensureCurrent();
            return nativeZinkSwap();
        }
        Win w;
        synchronized (lock) {
            w = windows.get(window);
            if (w == null || w.surface == 0L) {
                return false;
            }
            if (++swaps % SIZE_CHECK_EVERY == 0) {
                syncLayer(w);
            }
        }
        return JNI.invokePPI(dpy, w.surface, fnSwapBuffers) != 0;
    }

    static boolean setSwapInterval(int interval) {
        if (zink()) {
            // the osmesa bridge blits into a layer, there is nothing to pace
            swapInterval = interval < 0 ? 1 : interval;
            return true;
        }
        if (!eglReady) {
            return false;
        }
        int v = interval < 0 ? 1 : interval;
        boolean ok = JNI.invokePI(dpy, v, fnSwapInterval) != 0;
        if (ok) {
            swapInterval = interval;
        }
        return ok;
    }

    static boolean getSwapInterval(long out) {
        if (out == 0L) {
            return false;
        }
        MemoryUtil.memPutInt(out, swapInterval);
        return true;
    }

    static long currentWindow() {
        return currentThread()[0];
    }

    static long currentContext() {
        return currentThread()[1];
    }

    // minecraft keeps "which context is current" in static fields and does its gl work on threads
    // that never call SDL_GL_MakeCurrent, so a thread with no record of its own still draws on the
    // zink context. apply it here and answer with it instead of reporting 0, which is what made
    // the game print "no context is current" and skip gl calls on a healthy context.
    private static long[] currentThread() {
        long[] cur = current.get();
        if (cur[1] != 0L || lastZinkContext == 0L) {
            return cur;
        }
        try {
            nativeZinkEnsureCurrent();
        } catch (Throwable t) {
            return cur;
        }
        cur[0] = lastZinkWindow;
        cur[1] = lastZinkContext;
        return cur;
    }

    private static String threadName() {
        return Thread.currentThread().getName();
    }

    static boolean destroyContext(long context) {
        synchronized (lock) {
            Ctx c = contexts.remove(context);
            if (c == null) {
                return false;
            }
            long[] cur = current.get();
            if (c.zink) {
                if (cur[1] == context) {
                    nativeZinkReleaseCurrent();
                    cur[0] = 0L;
                    cur[1] = 0L;
                }
                if (lastZinkContext == context) {
                    lastZinkContext = 0L;
                    lastZinkWindow = 0L;
                }
                SDL3Bridge.warn("[SDL3 GL] destroying zink context 0x" + Long.toHexString(context) + " on " + threadName());
                nativeZinkDestroy(context);
                return true;
            }
            if (cur[1] == context) {
                JNI.invokePPPPI(dpy, 0L, 0L, 0L, fnMakeCurrent);
                cur[0] = 0L;
                cur[1] = 0L;
            }
            boolean ok = JNI.invokePPI(dpy, context, fnDestroyContext) != 0;
            Win w = windows.get(c.window);
            if (w != null) {
                dropIfUnused(w);
            }
            return ok;
        }
    }

    private static void dropIfUnused(Win w) {
        for (Ctx c : contexts.values()) {
            if (c.window == w.window) {
                return;
            }
        }
        destroyWindow(w);
    }

    // the window is about to be destroyed for real, its surface and metal view go first
    static void windowGone(long window) {
        if (!eglReady) {
            return;
        }
        synchronized (lock) {
            Win w = windows.get(window);
            if (w == null) {
                return;
            }
            long[] cur = current.get();
            if (cur[0] == window) {
                JNI.invokePPPPI(dpy, 0L, 0L, 0L, fnMakeCurrent);
                cur[0] = 0L;
                cur[1] = 0L;
            }
            destroyWindow(w);
        }
    }

    // SDL_SetError with the message as the format string, no varargs. ios arm64 passes varargs on the stack so '%' is escaped instead
    private static void setError(String message) {
        try {
            long fn = org.lwjgl.system.APIUtil.apiGetFunctionAddress(SDL.getLibrary(), "SDL_SetError");
            try (MemoryStack stack = MemoryStack.stackPush()) {
                ByteBuffer text = stack.UTF8(message.replace("%", "%%"));
                JNI.invokePI(MemoryUtil.memAddress(text), fn);
            }
        } catch (Throwable ignored) {
        }
    }
}
