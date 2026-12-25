// McMetalShims.c
// Definitions for McMetalShims.h: the real C globals mco_a1_sh /
// mco_hiz_tiled (initialised in the image, before any Swift runs),
// their accessors for Swift, and the non-variadic fcntl wrapper.
#include "McMetalShims.h"

#include <fcntl.h>

int32_t mco_a1_sh = 2;
int32_t mco_hiz_tiled = 0;

int32_t mcmetal_mco_a1_sh_get(void) { return mco_a1_sh; }
void mcmetal_mco_a1_sh_set(int32_t value) { mco_a1_sh = value; }

int32_t mcmetal_mco_hiz_tiled_get(void) { return mco_hiz_tiled; }
void mcmetal_mco_hiz_tiled_set(int32_t value) { mco_hiz_tiled = value; }

int mcmetal_fcntl_int(int fd, int cmd, int arg) {
    return fcntl(fd, cmd, arg);
}
