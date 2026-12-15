#pragma once

#include <stdbool.h>

enum { AMGameRefreshAuto = 0, AMGameRefresh60 = 60, AMGameRefresh120 = 120 };

// Thermal classes follow NSProcessInfoThermalState. Treat unknown classes as
// constrained until the system supplies a valid state.
static inline int AMGameRefreshRate(int setting, int maximum, bool lowPower, int thermal) {
    if (maximum <= 0) return 0;
    // Honor explicit high-refresh requests. iOS still controls the delivered rate.
    if (setting == AMGameRefresh120) return maximum < 120 ? maximum : 120;
    int target = setting == AMGameRefresh60 ? 60 : 120;
    if (thermal >= 3) target = 30;
    else if (lowPower || thermal < 0 || thermal == 2) target = 60;
    return maximum < target ? maximum : target;
}
