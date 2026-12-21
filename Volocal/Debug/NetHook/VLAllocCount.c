#include "VLAllocCount.h"
#include <dlfcn.h>
#include <stdatomic.h>
#include <pthread.h>

typedef void (malloc_logger_fn)(uint32_t, uintptr_t, uintptr_t, uintptr_t, uintptr_t, uint32_t);

static malloc_logger_fn **g_slot;
static malloc_logger_fn *g_prev;
// pthread TSD, not _Thread_local: first access of a TLV allocates via calloc, which re-enters the hook.
static pthread_key_t g_scope_key;
static _Atomic int g_key_ready;
static _Atomic int64_t g_allocs;
static _Atomic int64_t g_bytes;

// Runs inside malloc: must not allocate.
static void vl_hook(uint32_t type, uintptr_t a1, uintptr_t a2, uintptr_t a3, uintptr_t result, uint32_t skip) {
    if (g_prev) g_prev(type, a1, a2, a3, result, skip);
    if (atomic_load_explicit(&g_key_ready, memory_order_acquire) && pthread_getspecific(g_scope_key) && (type & 2) && result) {   // stack_logging_type_alloc
        atomic_fetch_add_explicit(&g_allocs, 1, memory_order_relaxed);
        atomic_fetch_add_explicit(&g_bytes, (int64_t)a2, memory_order_relaxed);
    }
}

void VLAllocCountStart(void) {
    if (g_slot) return;
    if (!atomic_load(&g_key_ready)) {
        if (pthread_key_create(&g_scope_key, 0) != 0) return;
        atomic_store_explicit(&g_key_ready, 1, memory_order_release);
    }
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

void VLAllocScopeBegin(void) { if (g_key_ready) pthread_setspecific(g_scope_key, (void *)1); }
void VLAllocScopeEnd(void) { if (g_key_ready) pthread_setspecific(g_scope_key, 0); }

void VLAllocCountRead(int64_t *allocs, int64_t *bytes) {
    *allocs = atomic_load_explicit(&g_allocs, memory_order_relaxed);
    *bytes = atomic_load_explicit(&g_bytes, memory_order_relaxed);
}

void VLAllocCountReset(void) {
    atomic_store_explicit(&g_allocs, 0, memory_order_relaxed);
    atomic_store_explicit(&g_bytes, 0, memory_order_relaxed);
}
