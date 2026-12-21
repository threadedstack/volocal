#include "VLAllocCount.h"
#include <dlfcn.h>
#include <stdatomic.h>

typedef void (malloc_logger_fn)(uint32_t, uintptr_t, uintptr_t, uintptr_t, uintptr_t, uint32_t);

static malloc_logger_fn **g_slot;
static malloc_logger_fn *g_prev;
static _Thread_local int tl_scope;
static _Atomic int64_t g_allocs;
static _Atomic int64_t g_bytes;

// Runs inside malloc: must not allocate.
static void vl_hook(uint32_t type, uintptr_t a1, uintptr_t a2, uintptr_t a3, uintptr_t result, uint32_t skip) {
    if (g_prev) g_prev(type, a1, a2, a3, result, skip);
    if (tl_scope && (type & 2) && result) {   // stack_logging_type_alloc
        atomic_fetch_add_explicit(&g_allocs, 1, memory_order_relaxed);
        atomic_fetch_add_explicit(&g_bytes, (int64_t)a2, memory_order_relaxed);
    }
}

void VLAllocCountStart(void) {
    if (g_slot) return;
    g_slot = (malloc_logger_fn **)dlsym(RTLD_DEFAULT, "malloc_logger");
    if (!g_slot) return;
    g_prev = *g_slot;
    *g_slot = vl_hook;
}

void VLAllocCountStop(void) {
    if (!g_slot) return;
    *g_slot = g_prev;
    g_slot = 0; g_prev = 0;
}

void VLAllocScopeBegin(void) { tl_scope = 1; }
void VLAllocScopeEnd(void) { tl_scope = 0; }

void VLAllocCountRead(int64_t *allocs, int64_t *bytes) {
    *allocs = atomic_load_explicit(&g_allocs, memory_order_relaxed);
    *bytes = atomic_load_explicit(&g_bytes, memory_order_relaxed);
}

void VLAllocCountReset(void) {
    atomic_store_explicit(&g_allocs, 0, memory_order_relaxed);
    atomic_store_explicit(&g_bytes, 0, memory_order_relaxed);
}
