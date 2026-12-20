package org.lwjgl.sdl;

import java.io.File;
import java.nio.file.*;
import java.nio.charset.StandardCharsets;
import java.util.*;
import org.lwjgl.system.MemoryStack;

/** Routes SDL finger events and text input for the active game window. */
public final class AmethystTouch {
    private AmethystTouch() {}

    public static final long DEVICE = 0x414d455448595354L;
    private static final int[] TYPES = {SDLEvents.SDL_EVENT_FINGER_DOWN, SDLEvents.SDL_EVENT_FINGER_UP,
        SDLEvents.SDL_EVENT_FINGER_MOTION, SDLEvents.SDL_EVENT_FINGER_CANCELED};
    private static final Map<Integer, float[]> fingers = new HashMap<>();
    private static final Set<Integer> retry = new HashSet<>();
    private static volatile boolean retryNeeded;
    private static volatile boolean active, inGui;
    private static final boolean METRICS = Boolean.getBoolean("amethyst.touch.metrics");
    private static volatile Stats stats;
    private static native void nativeEnable(boolean enabled, boolean gui);

    private static native void nativeKeyboard(boolean visible);
    private static native void nativeTextAreaChat(boolean known, boolean chat);
    private static native void nativeSetClipboard(String text);
    private static native String nativeGetClipboard();

    // SDL_SetTextInputArea tells us where the focused edit box sits.
    // Chat's box is at the bottom edge; creative search is at the top,
    // signs/books in the middle. Only chat may slide the game surface
    // up above the keyboard.
    public static void textArea(int x, int y, int w, int h, int windowHeight) {
        if (windowHeight <= 0 || h <= 0) return;
        boolean chat = (y + h) >= windowHeight * 0.8;
        try { nativeTextAreaChat(true, chat); } catch (Throwable ignored) {}
    }
    public static void textAreaCleared() {
        try { nativeTextAreaChat(false, false); } catch (Throwable ignored) {}
    }
    public static boolean setClipboard(String text) {
        try { nativeSetClipboard(text == null ? "" : text); return true; }
        catch (Throwable t) { return false; }
    }
    public static String getClipboard() {
        try { String s = nativeGetClipboard(); return s == null ? "" : s; }
        catch (Throwable t) { return null; }
    }
    private static volatile boolean textRequested;

    // Minecraft can focus an edit box before the render hook enters GUI mode.
    static void textInput(boolean requested) {
        if (textRequested == requested) return;
        textRequested = requested;
        if (active && inGui) nativeKeyboard(requested);
    }

    // Keep the entry point used by older adapter builds.
    public static void frame(boolean enabled, boolean gui) {
        setMode(enabled, gui);
        endPoll();
    }

    static void setMode(boolean enabled, boolean gui) {
        if (enabled != active || gui != inGui) {
            if (enabled && !active && METRICS) stats = new Stats();
            nativeEnable(enabled, gui);
            if (!enabled && stats != null) {
                stats.writer.cancel();
                stats = null;
            }
            inGui = gui;
            active = enabled;
            if (enabled && gui && textRequested) nativeKeyboard(true);
        }
    }

    static void endPoll() {
        if (retryNeeded) retryCancels();
        if (stats != null) stats.frame();
    }

    private static synchronized void retryCancels() {
        for (int id : new ArrayList<Integer>(retry)) {
            float[] p = fingers.get(id);
            if (p != null) push(SDL3Bridge.currentWindowId(), 3, id, p[0], p[1]);
        }
    }

    static synchronized void push(int window, int phase, int id, float x, float y) {
        Stats current = stats;
        float[] old = fingers.get(id);
        if ((phase == 0) == (old != null)) {
            if (current != null) current.invalid++;
            return;
        }
        try (MemoryStack stack = MemoryStack.stackPush()) {
            SDL_Event e = SDL_Event.calloc(stack);
            e.tfinger().set(TYPES[phase], SDLTimer.SDL_GetTicksNS(), DEVICE, id, x, y,
                old == null ? 0 : x-old[0], old == null ? 0 : y-old[1], phase == 0 || phase == 2 ? 1 : 0, window);
            if (!SDLEvents.SDL_PushEvent(e)) {
                if (current != null) current.failed++;
                if (phase == 1 || phase == 3) { retry.add(id); retryNeeded = true; }
                return;
            }
            if (phase == 0) fingers.put(id, new float[]{x,y});
            else if (phase == 2) { old[0] = x; old[1] = y; }
            else { fingers.remove(id); retry.remove(id); retryNeeded = !retry.isEmpty(); }
            if (current != null) current.sent(phase, fingers.size());
        }
    }

    static void gui(int action) {
        Stats current = stats;
        if (current != null) current.gui(action);
    }

    static void receivedIfTracking(long event) {
        if (stats != null) received(SDL_Event.create(event));
    }

    public static void received(SDL_Event event) {
        if (stats == null || event.type() < TYPES[0] || event.type() > TYPES[3]) return;
        SDL_TouchFingerEvent finger = event.tfinger();
        if (finger.touchID() == DEVICE) stats.received(finger);
    }

    // Constant memory. No samples, file handles or writer when metrics are disabled.
    private static final class Stats {
        private final long[] sent = new long[4], queue = new long[1001], frames = new long[1001];
        private final long[] touching = new long[1001], idle = new long[1001];
        private final long[] gui = new long[4];
        private boolean guiHeld;
        private final Set<Long> open = new HashSet<>();
        private long last, read, duplicates, unmatched, peak;
        private volatile long failed, invalid;
        final Timer writer = new Timer("Amethyst touch report", true);
        Stats() {
            String home = System.getenv("AME_HOME");
            if (home == null) return;
            Path dir = new File(home, "diagnostics").toPath();
            Path file = dir.resolve("touch-" + System.currentTimeMillis() + ".json");
            writer.schedule(new TimerTask() {
                public void run() {
                    try {
                        byte[] bytes = report().getBytes(StandardCharsets.UTF_8);
                        Files.createDirectories(dir);
                        Path tmp = dir.resolve(file.getFileName() + ".tmp");
                        Files.write(tmp, bytes);
                        Files.move(tmp, file, StandardCopyOption.ATOMIC_MOVE, StandardCopyOption.REPLACE_EXISTING);
                    } catch (Exception ex) { SDL3Bridge.warn("Touch report: " + ex.getClass().getSimpleName()); }
                }
            }, 1000, 5000);
        }
        synchronized void sent(int phase, int count) {
            sent[phase]++;
            peak = Math.max(peak, count);
        }
        synchronized void received(SDL_TouchFingerEvent e) {
            long id = e.fingerID();
            if (e.type() == TYPES[0]) { if (!open.add(id)) duplicates++; }
            else if (e.type() == TYPES[2]) { if (!open.contains(id)) unmatched++; }
            else if (!open.remove(id)) unmatched++;
            read++;
            record(queue, SDLTimer.SDL_GetTicksNS() - e.timestamp());
        }
        synchronized void gui(int action) {
            gui[action]++;
            guiHeld = action == 0 || action == 2;
        }
        synchronized void frame() {
            long now = System.nanoTime();
            if (last != 0) {
                record(frames, now - last);
                record(guiHeld || !open.isEmpty() ? touching : idle, now - last);
            }
            last = now;
        }
        void record(long[] bins, long ns) { bins[(int)Math.min(1000, Math.max(0, ns / 100000))]++; }
        double percentile(long[] bins, double p) {
            long total = 0, seen = 0;
            for (long n : bins) total += n;
            if (total == 0) return 0;
            for (int i=0; i<bins.length; i++) if ((seen += bins[i]) >= total*p) return i/10.0;
            return 100;
        }
        String report() {
            // Copy bounded counters only. Percentiles, formatting and I/O never hold the input lock.
            long[] totals, q, all, held, free;
            boolean dragging;
            synchronized (this) {
                totals = new long[]{sent[0],sent[1],sent[2],sent[3],read,
                    sent[0]+sent[1]+sent[2]+sent[3]-read,failed,invalid,duplicates,unmatched,
                    open.size(),peak,gui[0],gui[1],gui[2],gui[3]};
                dragging = guiHeld;
                q = queue.clone();
                all = frames.clone();
                held = touching.clone();
                free = idle.clone();
            }
            return String.format(Locale.ROOT,
                "{\"schema\":1,\"active\":%b,\"inGui\":%b,\"down\":%d,\"up\":%d,\"motion\":%d,\"cancel\":%d,\"received\":%d,\"pendingOrLost\":%d," +
                "\"pushFailures\":%d,\"invalidInput\":%d,\"duplicateDown\":%d,\"unmatched\":%d,\"open\":%d,\"peak\":%d," +
                "\"guiDown\":%d,\"guiUp\":%d,\"guiMoves\":%d,\"guiCancel\":%d,\"guiHeld\":%b," +
                "\"idleP99ms\":%.1f,\"touchP99ms\":%.1f," +
                "\"queueP95ms\":%.1f,\"queueP99ms\":%.1f,\"frameP95ms\":%.1f,\"frameP99ms\":%.1f}",
                active,inGui,totals[0],totals[1],totals[2],totals[3],totals[4],totals[5],
                totals[6],totals[7],totals[8],totals[9],totals[10],totals[11],
                totals[12],totals[13],totals[14],totals[15],dragging,percentile(free,.99),percentile(held,.99),
                percentile(q,.95),percentile(q,.99),percentile(all,.95),percentile(all,.99));
        }
    }
}
