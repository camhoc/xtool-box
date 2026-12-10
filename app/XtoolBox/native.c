// xtool-box native helpers. GPL-3.0. Adapted from ObeliskHello's obh_reserve_low (Obelisk iOS,
// GPL-3.0-only), using the public vm_region_recurse_64 call.
#include "native.h"
#include <mach/mach.h>
#include <sys/mman.h>

static void *low = MAP_FAILED;
static size_t lowBytes;

uintptr_t xb_reserve_low(size_t bytes) {
    if (low != MAP_FAILED) return (uintptr_t)low;
    const uint64_t limit = (uint64_t)1 << 36;   // 64 GiB
    vm_address_t addr = 0x100000000, hole = 0;
    while (addr < limit) {
        vm_address_t next = addr;
        vm_size_t size = 0;
        natural_t depth = 0;
        vm_region_submap_short_info_data_64_t info;
        mach_msg_type_number_t count = VM_REGION_SUBMAP_SHORT_INFO_COUNT_64;
        if (vm_region_recurse_64(mach_task_self(), &next, &size, &depth,
                                 (vm_region_recurse_info_t)&info, &count) != KERN_SUCCESS) next = limit;
        if (next - addr >= bytes) { hole = addr; break; }
        if (!size) break;
        addr = next + size;
    }
    void *p = MAP_FAILED;
    if (hole) p = mmap((void *)hole, bytes, PROT_NONE, MAP_PRIVATE | MAP_ANON | MAP_FIXED, -1, 0);
    if (p == MAP_FAILED) p = mmap(NULL, bytes, PROT_NONE, MAP_PRIVATE | MAP_ANON, -1, 0);
    if (p == MAP_FAILED) return 0;
    if ((uintptr_t)p + bytes > limit) { munmap(p, bytes); return 0; }
    low = p;
    lowBytes = bytes;
    return (uintptr_t)p;
}

void xb_release_low(void) {
    if (low == MAP_FAILED) return;
    munmap(low, lowBytes);
    low = MAP_FAILED;
}
