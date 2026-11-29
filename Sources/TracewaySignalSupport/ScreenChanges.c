#include "TracewaySignalSupport.h"
#include <stdatomic.h>

// Bumped from the main thread's hottest paths (every layer property change):
// one relaxed increment, no lock, no ordering with other memory.
static _Atomic(unsigned long long) screen_changes;

void tw_mark_screen_changed(void) {
    atomic_fetch_add_explicit(&screen_changes, 1, memory_order_relaxed);
}

unsigned long long tw_screen_changes(void) {
    return atomic_load_explicit(&screen_changes, memory_order_relaxed);
}
