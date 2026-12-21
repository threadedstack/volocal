#ifndef VLAllocCount_h
#define VLAllocCount_h
#include <stdint.h>

/// DEBUG measurement of heap allocations made by ONE thread inside a begin/end scope (F04 `fps`: the Canvas
/// closure). Installs a chained `malloc_logger`; outside a scope the hook only forwards.
void VLAllocCountStart(void);
void VLAllocCountStop(void);
void VLAllocScopeBegin(void);
void VLAllocScopeEnd(void);
void VLAllocCountRead(int64_t *allocs, int64_t *bytes);
void VLAllocCountReset(void);
#endif
