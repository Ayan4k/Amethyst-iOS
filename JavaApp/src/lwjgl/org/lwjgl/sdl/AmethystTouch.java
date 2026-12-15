package org.lwjgl.sdl;

import java.util.*;
import org.lwjgl.system.MemoryStack;

/** Called by the 26.4 adapter only after TouchController has registered its SDL handler. */
public final class AmethystTouch {
    private AmethystTouch() {}
    public static final long DEVICE = 0x414d455448595354L;
    private static final int[] TYPES = {SDLEvents.SDL_EVENT_FINGER_DOWN, SDLEvents.SDL_EVENT_FINGER_UP,
        SDLEvents.SDL_EVENT_FINGER_MOTION, SDLEvents.SDL_EVENT_FINGER_CANCELED};
    private static final Map<Integer, float[]> fingers = new HashMap<>();
    private static final Set<Integer> retry = new HashSet<>();
    private static volatile boolean retryNeeded;
    private static volatile boolean active, inGui;
    private static native void nativeEnable(boolean enabled, boolean gui);

    public static void frame(boolean enabled, boolean gui) {
        if (enabled != active || gui != inGui) {
            nativeEnable(enabled, gui);
            inGui = gui;
            active = enabled;
        }
        if (retryNeeded) retryCancels();
    }

    private static synchronized void retryCancels() {
        for (int id : new ArrayList<Integer>(retry)) {
            float[] p = fingers.get(id);
            if (p != null) push(SDL3Bridge.currentWindowId(), 3, id, p[0], p[1]);
        }
    }

    static synchronized void push(int window, int phase, int id, float x, float y) {
        float[] old = fingers.get(id);
        if ((phase == 0) == (old != null)) {
            return;
        }
        try (MemoryStack stack = MemoryStack.stackPush()) {
            SDL_Event e = SDL_Event.calloc(stack);
            e.tfinger().set(TYPES[phase], SDLTimer.SDL_GetTicksNS(), DEVICE, id, x, y,
                old == null ? 0 : x-old[0], old == null ? 0 : y-old[1], phase == 0 || phase == 2 ? 1 : 0, window);
            if (!SDLEvents.SDL_PushEvent(e)) {
                if (phase == 1 || phase == 3) { retry.add(id); retryNeeded = true; }
                return;
            }
            if (phase == 0) fingers.put(id, new float[]{x,y});
            else if (phase == 2) { old[0] = x; old[1] = y; }
            else { fingers.remove(id); retry.remove(id); retryNeeded = !retry.isEmpty(); }
        }
    }

    // The adapter can call this hook even in builds without the optional counters.
    public static void received(SDL_Event event) {}
}
