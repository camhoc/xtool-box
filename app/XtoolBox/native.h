// xtool-box native helpers. GPL-3.0.
#pragma once
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// Holds the first free hole of `bytes` below 64 GiB, so StikDebug's JIT region can land there
// (Madeira and ObeliskHello: JIT code above 64 GiB faulted on its first instruction).
// Call at launch. Returns the address, or 0.
uintptr_t xb_reserve_low(size_t bytes);
// Gives the hole back, just before asking the debugger for the region.
void xb_release_low(void);

#ifdef __cplusplus
}
#endif
