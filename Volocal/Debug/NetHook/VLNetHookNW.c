// G1 #3: C Network.framework entry points (nw_connection / nw_connection_group / nw_browser / nw_listener
// start) plus observation of nw_path_monitor. A blocked object is NEVER started. Because cancelling an
// unstarted C object delivers no state callback, the hooks capture each object's state handler and queue
// when the app sets them (stored as associated objects) and deliver a synthetic `cancelled` themselves.
#include "VLNetHook.h"
#if DEBUG
#include "fishhook.h"
#include <Network/Network.h>
#include <objc/runtime.h>
#include <dispatch/dispatch.h>
#include <Block.h>
#include <CoreFoundation/CoreFoundation.h>
#include <string.h>
#include <arpa/inet.h>
#include <netinet/in.h>
#include <sys/socket.h>

extern void vl_offline_start_passed(void);
extern void vl_offline_start_denied(void);
extern void vl_offline_pathmonitor_observed(void);

static char kHandler, kQueue;

static char kClaim;
/// Exactly-once guard for `cancelled`: the framework's own callback (when it delivers one) and the synthetic one
/// race to claim a 4-byte flag stored on the object; the loser is dropped.
static bool claim_cancelled(void *obj) {
    CFMutableDataRef d = (CFMutableDataRef)objc_getAssociatedObject((id)obj, &kClaim);
    if (!d) return true;
    return __sync_bool_compare_and_swap((volatile int *)CFDataGetMutableBytePtr(d), 0, 1);
}
static void arm_claim(void *obj) {
    CFMutableDataRef d = CFDataCreateMutable(NULL, sizeof(int));
    CFDataSetLength(d, sizeof(int));
    memset(CFDataGetMutableBytePtr(d), 0, sizeof(int));
    objc_setAssociatedObject((id)obj, &kClaim, (id)d, OBJC_ASSOCIATION_RETAIN);
    CFRelease(d);
}
typedef void (^vl_state_h)(int, nw_error_t);
/// Wraps the caller's handler so `cancelled` is delivered once, and remembers the wrapper for synthetic delivery.
static id stash_handler(void *obj, id h, int cancelledState) {
    if (!h) { objc_setAssociatedObject((id)obj, &kHandler, NULL, OBJC_ASSOCIATION_COPY); return NULL; }
    if (!objc_getAssociatedObject((id)obj, &kClaim)) arm_claim(obj);
    vl_state_h hh = (vl_state_h)h;
    vl_state_h w = ^(int st, nw_error_t e) { if (st == cancelledState && !claim_cancelled(obj)) return; hh(st, e); };
    id wc = (id)Block_copy(w);
    objc_setAssociatedObject((id)obj, &kHandler, wc, OBJC_ASSOCIATION_COPY);
    return wc;   // caller passes it on and then Block_release()s it
}
static void stash_queue(void *obj, dispatch_queue_t q) { objc_setAssociatedObject((id)obj, &kQueue, (id)q, OBJC_ASSOCIATION_RETAIN); }

static void deliver_cancelled(void *obj, int cancelledState) {
    vl_state_h h = (vl_state_h)objc_getAssociatedObject((id)obj, &kHandler);
    dispatch_queue_t q = (dispatch_queue_t)objc_getAssociatedObject((id)obj, &kQueue);
    if (!h) return;
    dispatch_async(q ?: dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{ h(cancelledState, NULL); });   // wrapper dedups
}

// ---- nw_connection ----
static void (*o_conn_start)(nw_connection_t);
static void (*o_conn_set_h)(nw_connection_t, nw_connection_state_changed_handler_t);
static void (*o_conn_set_q)(nw_connection_t, dispatch_queue_t);
static void h_conn_set_h(nw_connection_t c, nw_connection_state_changed_handler_t h) { id w = stash_handler(c, (id)h, (int)nw_connection_state_cancelled); o_conn_set_h(c, (nw_connection_state_changed_handler_t)w); if (w) Block_release(w); }
static void h_conn_set_q(nw_connection_t c, dispatch_queue_t q) { stash_queue(c, q); o_conn_set_q(c, q); }
static bool conn_remote(nw_connection_t c, char *buf, size_t n) {
    nw_endpoint_t ep = nw_connection_copy_endpoint(c);
    if (!ep) { strlcpy(buf, "?", n); return true; }
    const char *h = nw_endpoint_get_hostname(ep);
    switch (nw_endpoint_get_type(ep)) {
        case nw_endpoint_type_address: {
            const struct sockaddr *sa = nw_endpoint_get_address(ep);
            if (sa && sa->sa_family == AF_INET) {
                const struct sockaddr_in *a = (const struct sockaddr_in *)sa;
                if ((ntohl(a->sin_addr.s_addr) >> 24) == 127) return false;
                inet_ntop(AF_INET, &a->sin_addr, buf, (socklen_t)n); return true;
            }
            if (sa && sa->sa_family == AF_INET6) {
                const struct sockaddr_in6 *a = (const struct sockaddr_in6 *)sa;
                if (IN6_IS_ADDR_LOOPBACK(&a->sin6_addr)) return false;
                inet_ntop(AF_INET6, &a->sin6_addr, buf, (socklen_t)n); return true;
            }
            return false;
        }
        case nw_endpoint_type_host: case nw_endpoint_type_url:
            if (h && (!strcmp(h, "localhost") || !strcmp(h, "127.0.0.1") || !strcmp(h, "::1"))) return false;
            strlcpy(buf, h ?: "?", n); return true;
        case nw_endpoint_type_bonjour_service: strlcpy(buf, "bonjour-service", n); return true;
        default: return false;   // unix / unknown
    }
}
static void h_conn_start(nw_connection_t c) {
    char b[256];
    if (conn_remote(c, b, sizeof b) && vl_offline_block("nw_connection_start", b)) {
        vl_offline_start_denied();
        nw_connection_cancel(c);                       // never started: no path evaluation, no socket
        deliver_cancelled(c, nw_connection_state_cancelled);
        return;
    }
    vl_offline_start_passed();
    o_conn_start(c);
}

// ---- nw_connection_group ----
static void (*o_grp_start)(nw_connection_group_t);
static void (*o_grp_set_h)(nw_connection_group_t, nw_connection_group_state_changed_handler_t);
static void (*o_grp_set_q)(nw_connection_group_t, dispatch_queue_t);
static void h_grp_set_h(nw_connection_group_t c, nw_connection_group_state_changed_handler_t h) { id w = stash_handler(c, (id)h, (int)nw_connection_group_state_cancelled); o_grp_set_h(c, (nw_connection_group_state_changed_handler_t)w); if (w) Block_release(w); }
static void h_grp_set_q(nw_connection_group_t c, dispatch_queue_t q) { stash_queue(c, q); o_grp_set_q(c, q); }
static void h_grp_start(nw_connection_group_t g) {
    if (vl_offline_block("nw_connection_group_start", "multicast-group")) {
        vl_offline_start_denied();
        nw_connection_group_cancel(g);
        deliver_cancelled(g, nw_connection_group_state_cancelled);
        return;
    }
    vl_offline_start_passed();
    o_grp_start(g);
}

// ---- nw_browser ----
static void (*o_br_start)(nw_browser_t);
static void (*o_br_set_h)(nw_browser_t, nw_browser_state_changed_handler_t);
static void (*o_br_set_q)(nw_browser_t, dispatch_queue_t);
static void h_br_set_h(nw_browser_t c, nw_browser_state_changed_handler_t h) { id w = stash_handler(c, (id)h, (int)nw_browser_state_cancelled); o_br_set_h(c, (nw_browser_state_changed_handler_t)w); if (w) Block_release(w); }
static void h_br_set_q(nw_browser_t c, dispatch_queue_t q) { stash_queue(c, q); o_br_set_q(c, q); }
static void h_br_start(nw_browser_t b) {
    if (vl_offline_block("nw_browser_start", "bonjour-browse")) {
        vl_offline_start_denied();
        nw_browser_cancel(b);
        deliver_cancelled(b, nw_browser_state_cancelled);
        return;
    }
    vl_offline_start_passed();
    o_br_start(b);
}

// ---- nw_listener (any listener opens a port / may advertise over mDNS: always denied under the guard) ----
static void (*o_ls_start)(nw_listener_t);
static void (*o_ls_set_h)(nw_listener_t, nw_listener_state_changed_handler_t);
static void (*o_ls_set_q)(nw_listener_t, dispatch_queue_t);
static void h_ls_set_h(nw_listener_t c, nw_listener_state_changed_handler_t h) { id w = stash_handler(c, (id)h, (int)nw_listener_state_cancelled); o_ls_set_h(c, (nw_listener_state_changed_handler_t)w); if (w) Block_release(w); }
static void h_ls_set_q(nw_listener_t c, dispatch_queue_t q) { stash_queue(c, q); o_ls_set_q(c, q); }
static void h_ls_start(nw_listener_t l) {
    if (vl_offline_block("nw_listener_start", "listener")) {
        vl_offline_start_denied();
        nw_listener_cancel(l);
        deliver_cancelled(l, nw_listener_state_cancelled);
        return;
    }
    vl_offline_start_passed();
    o_ls_start(l);
}

// ---- nw_path_monitor: passive observation (sends no packets); counted, never blocked ----
static void (*o_pm_start)(nw_path_monitor_t);
static void h_pm_start(nw_path_monitor_t m) { vl_offline_pathmonitor_observed(); o_pm_start(m); }

void vl_nethook_install_nw(void) {
    struct rebinding r[] = {
        {"nw_connection_start", h_conn_start, (void **)&o_conn_start},
        {"nw_connection_set_state_changed_handler", h_conn_set_h, (void **)&o_conn_set_h},
        {"nw_connection_set_queue", h_conn_set_q, (void **)&o_conn_set_q},
        {"nw_connection_group_start", h_grp_start, (void **)&o_grp_start},
        {"nw_connection_group_set_state_changed_handler", h_grp_set_h, (void **)&o_grp_set_h},
        {"nw_connection_group_set_queue", h_grp_set_q, (void **)&o_grp_set_q},
        {"nw_browser_start", h_br_start, (void **)&o_br_start},
        {"nw_browser_set_state_changed_handler", h_br_set_h, (void **)&o_br_set_h},
        {"nw_browser_set_queue", h_br_set_q, (void **)&o_br_set_q},
        {"nw_listener_start", h_ls_start, (void **)&o_ls_start},
        {"nw_listener_set_state_changed_handler", h_ls_set_h, (void **)&o_ls_set_h},
        {"nw_listener_set_queue", h_ls_set_q, (void **)&o_ls_set_q},
        {"nw_path_monitor_start", h_pm_start, (void **)&o_pm_start},
    };
    rebind_symbols(r, sizeof r / sizeof r[0]);
}
#else
void vl_nethook_install_nw(void) {}
#endif
