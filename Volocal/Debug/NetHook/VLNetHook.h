#ifndef VLNetHook_h
#define VLNetHook_h
#include <stdbool.h>

/// DEBUG-only socket/Network.framework interposer used by OfflineGuard. Rebinds `connect`,
/// `connectx`, `sendto`, `getaddrinfo` and `nw_connection_start` in every loaded image.
/// Non-loopback attempts call back into `vl_offline_block(kind, host)` (implemented in Swift);
/// a true result makes the call fail (ENETUNREACH / EAI_NONAME / cancelled connection).
void vl_nethook_install(void);
void vl_nethook_install_cf(void);   /* CFStream/NSStream/CFSocket/CFHost/resolver (VLNetHookCF.c) */
void vl_nethook_install_nw(void);   /* C nw_* start entry points (VLNetHookNW.c) */

/// Implemented in Swift (OfflineGuard). Returns true when the attempt must be blocked.
bool vl_offline_block(const char *kind, const char *host);

#endif
