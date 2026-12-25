// McMetalShims.h
// The few pieces of libmcmetal that must be real C, not Swift:
//
//  * mco_a1_sh / mco_hiz_tiled are data symbols other code (the mcopt
//    side) can read and write directly, so they are plain C globals
//    with their initial values in the image (__DATA / __BSS), set by
//    dyld before any code runs. A Swift global would instead be
//    lazily initialised on first Swift access: a C/Java write that
//    landed before that access would be overwritten by the Swift
//    initialiser, and a C read before it would see 0, not 2.
//    (@_silgen_name on a Swift var does not make it a C global.)
//    Swift reaches them through the mcmetal_*_get/set accessors
//    below, which read/write the C storage directly, so there is
//    exactly one copy and no lazy-initialiser race either way.
//
//  * fcntl is variadic in C. Calling a variadic function through a
//    fixed-argument @_silgen_name declaration is an ABI mismatch on
//    arm64 (variadic arguments are passed on the stack, fixed ones
//    in registers), so Swift calls the non-variadic wrapper instead
//    and the variadic call happens here, in C, where it is correct.
#ifndef MCMETAL_SHIMS_H
#define MCMETAL_SHIMS_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// A1 exact-cull region shift: every list with a table gets a region
// of A1_REGION blocks (2^mco_a1_sh quads each). Default 2.
extern int32_t mco_a1_sh;

// Set from Java (-Dmcopt.own.hizTile) before the first depth pyramid.
// Default 0.
extern int32_t mco_hiz_tiled;

// Accessors for the Swift side (see the note above).
int32_t mcmetal_mco_a1_sh_get(void);
void mcmetal_mco_a1_sh_set(int32_t value);
int32_t mcmetal_mco_hiz_tiled_get(void);
void mcmetal_mco_hiz_tiled_set(int32_t value);

// fcntl(fd, cmd, arg) for the int-argument commands (e.g.
// F_SETNOSIGPIPE), as a plain non-variadic function.
int mcmetal_fcntl_int(int fd, int cmd, int arg);

#ifdef __cplusplus
}
#endif

#endif  // MCMETAL_SHIMS_H
