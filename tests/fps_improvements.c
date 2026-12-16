#include "../Natives/FPSImprovements.h"
#include <assert.h>
#include <stdio.h>

int main(void) {
    // Dynamic resolution: sustained slow frames step down, clamp at 50%.
    ame_dynres_t s = ame_dynres_init();
    float changed = -1;
    for (int i = 0; i < 40; i++) { float r = ame_dynres_update(&s, 33.0, 60, 10.0 + i * 0.033); if (r > 0) changed = r; }
    assert(changed > 0.85f && changed < 0.95f);
    // Cooldown blocks an immediate second change.
    changed = -1;
    for (int i = 0; i < 40; i++) { float r = ame_dynres_update(&s, 33.0, 60, 11.5 + i * 0.033); if (r > 0) changed = r; }
    assert(changed == -1.0f);
    // Repeated slow periods never go below 50% of the ceiling.
    double t = 20.0;
    for (int round = 0; round < 20; round++) {
        for (int i = 0; i < 40; i++) ame_dynres_update(&s, 50.0, 60, t + i * 0.05);
        t += 5.0;
    }
    assert(s.scale == 0.5f);
    // Sustained fast frames step back up, never above 100%.
    for (int round = 0; round < 20; round++) {
        for (int i = 0; i < 300; i++) ame_dynres_update(&s, 4.0, 60, t + i * 0.004);
        t += 5.0;
    }
    assert(s.scale == 1.0f);
    // In-budget frames change nothing (hysteresis band).
    ame_dynres_t s2 = ame_dynres_init();
    for (int i = 0; i < 500; i++) assert(ame_dynres_update(&s2, 16.7, 60, i * 0.0167) == -1.0f);
    assert(s2.scale == 1.0f);

    assert(ame_swap_interval(true) == 1);
    assert(ame_swap_interval(false) == 0);
    assert(ame_mesa_cache_size_mb(0) == 512);
    assert(ame_mesa_cache_size_mb(-1) == 512);
    assert(ame_mesa_cache_size_mb(128) == 128);

    assert(!ame_metallum_supported(1, 21));
    assert(!ame_metallum_supported(26, 1));
    assert(ame_metallum_supported(26, 2));
    assert(ame_metallum_supported(26, 4));
    assert(ame_metallum_supported(27, 0));
    puts("fps improvements: dynamic resolution, swap interval, cache size, metallum gate passed");
}
