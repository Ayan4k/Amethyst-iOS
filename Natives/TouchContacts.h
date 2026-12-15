#pragma once
#include <stdint.h>
#include <stddef.h>
#include <stdbool.h>
#include <math.h>

// UIKit owns the touch identity. Only its monotonically assigned number leaves this thread.
enum { AMDown, AMUp, AMMotion, AMCancel };
typedef struct { uintptr_t key; int id; float x, y; } AMContact;
typedef struct { AMContact slots[32]; unsigned next; } AMContacts;

static inline bool AMContactUpdate(AMContacts *state, uintptr_t key, int action,
                                   double x, double y, double w, double h, AMContact *out) {
    if (!key) return false;
    AMContact *slot = NULL, *empty = NULL;
    for (unsigned i = 0; i < sizeof(state->slots)/sizeof(*state->slots); i++) {
        AMContact *s = &state->slots[i];
        if (s->key == key) { slot = s; break; }
        if (!s->key && !empty) empty = s;
    }
    bool valid = w > 0 && h > 0 && isfinite(w) && isfinite(h) && isfinite(x) && isfinite(y);
    if (action == AMDown) {
        if (!valid || slot || !empty) return false;
        if (++state->next > INT32_MAX) state->next = 1;
        slot = empty;
        *slot = (AMContact){key, (int)state->next, 0, 0};
    } else if (!slot) return false;
    if (valid && action != AMCancel) {
        float nx = fmin(1, fmax(0, x / w)), ny = fmin(1, fmax(0, y / h));
        if (action == AMMotion && nx == slot->x && ny == slot->y) return false;
        slot->x = nx;
        slot->y = ny;
    } else if (action == AMMotion) return false;
    *out = *slot;
    if (action == AMUp || action == AMCancel) slot->key = 0;
    return true;
}
