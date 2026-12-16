#pragma once

#include <stdbool.h>

// Pure FPS policy logic, kept header-only so tests/fps_improvements.c can
// exercise it without linking the app. No renderer or UIKit state in here.

// Dynamic resolution: scale is a fraction of the user's manual resolution
// ceiling, clamped to 50-100% of that ceiling. Changes need a sustained
// streak (hysteresis) and respect a cooldown, so a single hitch or a menu
// screen cannot make the drawable resize back and forth.
typedef struct {
    float scale;
    double lastChangeTime;
    int slowStreak;
    int fastStreak;
} ame_dynres_t;

static inline ame_dynres_t ame_dynres_init(void) {
    ame_dynres_t s = {1.0f, 0.0, 0, 0};
    return s;
}

// Returns the new scale when it changes, or -1 when it stays. frameMs is the
// measured frame interval, targetFps the user's target, nowSec monotonic.
static inline float ame_dynres_update(ame_dynres_t *s, double frameMs,
                                      int targetFps, double nowSec) {
    if (!s || targetFps <= 0 || frameMs <= 0) return -1.0f;
    double budgetMs = 1000.0 / targetFps;
    if (frameMs > budgetMs * 1.15) {
        s->slowStreak++;
        s->fastStreak = 0;
    } else if (frameMs < budgetMs * 0.75) {
        s->fastStreak++;
        s->slowStreak = 0;
    } else {
        s->slowStreak = 0;
        s->fastStreak = 0;
    }
    if (nowSec - s->lastChangeTime < 2.0) return -1.0f; // cooldown
    if (s->slowStreak >= 30 && s->scale > 0.5f) {
        s->scale -= 0.1f;
        if (s->scale < 0.5f) s->scale = 0.5f;
    } else if (s->fastStreak >= 240 && s->scale < 1.0f) {
        s->scale += 0.05f;
        if (s->scale > 1.0f) s->scale = 1.0f;
    } else {
        return -1.0f;
    }
    s->slowStreak = 0;
    s->fastStreak = 0;
    s->lastChangeTime = nowSec;
    return s->scale;
}

// Vsync on means swap interval 1 (present on vsync); off means 0.
static inline int ame_swap_interval(bool vsyncEnabled) {
    return vsyncEnabled ? 1 : 0;
}

// Mesa shader disk cache: bounded 512 MB unless the user set a size.
static inline long ame_mesa_cache_size_mb(long prefMB) {
    return prefMB > 0 ? prefMB : 512;
}

// Metallum hooks the 26.x graphics-backend interface (PreferredGraphicsApi),
// which first appears in 26.2 alongside the Vulkan backend. Older games must
// fall back to Zink instead of loading the agent.
static inline bool ame_metallum_supported(int major, int minor) {
    return major > 26 || (major == 26 && minor >= 2);
}
