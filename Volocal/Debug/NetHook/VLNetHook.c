#include "VLNetHook.h"
#if DEBUG
#include "fishhook.h"
#include <sys/socket.h>
#include <sys/types.h>
#include <sys/uio.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <netdb.h>
#include <errno.h>
#include <string.h>
#include <dispatch/dispatch.h>
#include <Network/Network.h>

static int (*orig_connect)(int, const struct sockaddr *, socklen_t);
static int (*orig_connectx)(int, const sa_endpoints_t *, sae_associd_t, unsigned int, const struct iovec *, unsigned int, size_t *, sae_connid_t *);
static ssize_t (*orig_sendto)(int, const void *, size_t, int, const struct sockaddr *, socklen_t);
static int (*orig_getaddrinfo)(const char *, const char *, const struct addrinfo *, struct addrinfo **);
static void (*orig_nw_connection_start)(nw_connection_t);

/// Returns true (and fills `buf`) for a non-loopback, non-unix address.
static bool remote_host(const struct sockaddr *sa, char *buf, size_t n) {
    if (!sa) return false;
    if (sa->sa_family == AF_INET) {
        const struct sockaddr_in *a = (const struct sockaddr_in *)sa;
        if ((ntohl(a->sin_addr.s_addr) >> 24) == 127 || a->sin_addr.s_addr == 0) return false;
        inet_ntop(AF_INET, &a->sin_addr, buf, (socklen_t)n);
        return true;
    }
    if (sa->sa_family == AF_INET6) {
        const struct sockaddr_in6 *a = (const struct sockaddr_in6 *)sa;
        if (IN6_IS_ADDR_LOOPBACK(&a->sin6_addr) || IN6_IS_ADDR_UNSPECIFIED(&a->sin6_addr)) return false;
        inet_ntop(AF_INET6, &a->sin6_addr, buf, (socklen_t)n);
        return true;
    }
    return false;
}

static int hook_connect(int fd, const struct sockaddr *sa, socklen_t len) {
    char host[INET6_ADDRSTRLEN + 8];
    if (remote_host(sa, host, sizeof host) && vl_offline_block("connect", host)) { errno = ENETUNREACH; return -1; }
    return orig_connect(fd, sa, len);
}

static int hook_connectx(int fd, const sa_endpoints_t *ep, sae_associd_t a, unsigned int f, const struct iovec *iov,
                         unsigned int iovcnt, size_t *len, sae_connid_t *cid) {
    char host[INET6_ADDRSTRLEN + 8];
    if (ep && remote_host(ep->sae_dstaddr, host, sizeof host) && vl_offline_block("connectx", host)) { errno = ENETUNREACH; return -1; }
    return orig_connectx(fd, ep, a, f, iov, iovcnt, len, cid);
}

static ssize_t hook_sendto(int fd, const void *buf, size_t n, int flags, const struct sockaddr *to, socklen_t tolen) {
    char host[INET6_ADDRSTRLEN + 8];
    if (remote_host(to, host, sizeof host) && vl_offline_block("sendto", host)) { errno = ENETUNREACH; return -1; }
    return orig_sendto(fd, buf, n, flags, to, tolen);
}

static int hook_getaddrinfo(const char *node, const char *service, const struct addrinfo *hints, struct addrinfo **res) {
    if (node && *node && strcmp(node, "localhost") != 0) {
        struct in_addr a4; struct in6_addr a6;
        bool literal = inet_pton(AF_INET, node, &a4) == 1 || inet_pton(AF_INET6, node, &a6) == 1;
        bool loop = (literal && ((inet_pton(AF_INET, node, &a4) == 1 && (ntohl(a4.s_addr) >> 24) == 127) ||
                                 (inet_pton(AF_INET6, node, &a6) == 1 && IN6_IS_ADDR_LOOPBACK(&a6))));
        if (!loop && vl_offline_block("getaddrinfo", node)) return EAI_NONAME;
    }
    return orig_getaddrinfo(node, service, hints, res);
}

static void hook_nw_connection_start(nw_connection_t c) {
    nw_endpoint_t ep = nw_connection_copy_endpoint(c);
    bool block = false;
    if (ep) {
        char addr[INET6_ADDRSTRLEN + 8] = {0};
        const char *h = nw_endpoint_get_hostname(ep);
        switch (nw_endpoint_get_type(ep)) {
            case nw_endpoint_type_address: {
                const struct sockaddr *sa = nw_endpoint_get_address(ep);
                if (remote_host(sa, addr, sizeof addr)) block = vl_offline_block("nw_connection_start", addr);
                break;
            }
            case nw_endpoint_type_bonjour_service:
                block = vl_offline_block("nw_connection_start", "bonjour-service");
                break;
            case nw_endpoint_type_host:
            case nw_endpoint_type_url:
                if (h && strcmp(h, "localhost") != 0 && strcmp(h, "127.0.0.1") != 0 && strcmp(h, "::1") != 0)
                    block = vl_offline_block("nw_connection_start", h);
                break;
            default: break;
        }
    }
    if (block) {
        // Never start the connection; cancel it so its state handler sees `cancelled`.
        nw_connection_cancel(c);
        return;
    }
    orig_nw_connection_start(c);
}

/// Swift `NWConnection.start(queue:)` / `NWConnectionGroup.start(queue:)`. The Swift overlay lives in the
/// dyld shared cache, where its internal calls cannot be rebound, but every call from the app image (and
/// from statically linked packages) goes through an undefined-symbol stub that fishhook can rebind.
/// `self` arrives in the swift context register (x20).
#define SWIFT_CC __attribute__((swiftcall))
#define SWIFT_CTX __attribute__((swift_context))
extern bool vl_offline_nwconnection_block(void *conn);
extern bool vl_offline_nwgroup_block(void *group);
extern bool vl_offline_nwbrowser_block(void *browser);
extern void vl_offline_nwconnection_deny(void *conn, dispatch_queue_t q);
extern void vl_offline_nwgroup_deny(void *group, dispatch_queue_t q);
extern void vl_offline_nwbrowser_deny(void *browser, dispatch_queue_t q);
extern void vl_offline_start_passed(void);
static SWIFT_CC void (*orig_swift_browser_start)(dispatch_queue_t, SWIFT_CTX void *);
static SWIFT_CC void (*orig_swift_conn_start)(dispatch_queue_t, SWIFT_CTX void *);
static SWIFT_CC void (*orig_swift_group_start)(dispatch_queue_t, SWIFT_CTX void *);
// A blocked connection / group / browser is NEVER started: the real `start` is not called, so Network.framework
// never evaluates a path, resolves a name, opens a socket or sends a Bonjour/multicast packet. The `deny` callback
// (Swift) only reports `cancelled` to the caller's state handler on the caller's queue, with no network involvement.
static SWIFT_CC void hook_swift_conn_start(dispatch_queue_t q, SWIFT_CTX void *self_) {
    if (vl_offline_nwconnection_block(self_)) { vl_offline_nwconnection_deny(self_, q); return; }
    vl_offline_start_passed();
    orig_swift_conn_start(q, self_);
}
static SWIFT_CC void hook_swift_group_start(dispatch_queue_t q, SWIFT_CTX void *self_) {
    if (vl_offline_nwgroup_block(self_)) { vl_offline_nwgroup_deny(self_, q); return; }
    vl_offline_start_passed();
    orig_swift_group_start(q, self_);
}

static SWIFT_CC void hook_swift_browser_start(dispatch_queue_t q, SWIFT_CTX void *self_) {
    if (vl_offline_nwbrowser_block(self_)) { vl_offline_nwbrowser_deny(self_, q); return; }
    vl_offline_start_passed();
    orig_swift_browser_start(q, self_);
}

static ssize_t (*orig_sendmsg)(int, const struct msghdr *, int);
static ssize_t hook_sendmsg(int fd, const struct msghdr *m, int flags) {
    char host[INET6_ADDRSTRLEN + 8];
    if (m && remote_host((const struct sockaddr *)m->msg_name, host, sizeof host) && vl_offline_block("sendmsg", host)) { errno = ENETUNREACH; return -1; }
    return orig_sendmsg(fd, m, flags);
}

void vl_nethook_install(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        struct rebinding r[] = {
            {"connect", hook_connect, (void **)&orig_connect},
            {"connectx", hook_connectx, (void **)&orig_connectx},
            {"sendto", hook_sendto, (void **)&orig_sendto},
            {"sendmsg", hook_sendmsg, (void **)&orig_sendmsg},
            {"$s7Network9NWBrowserC5start5queueySo012OS_dispatch_D0C_tF", hook_swift_browser_start, (void **)&orig_swift_browser_start},
            {"getaddrinfo", hook_getaddrinfo, (void **)&orig_getaddrinfo},
            {"nw_connection_start", hook_nw_connection_start, (void **)&orig_nw_connection_start},
            {"$s7Network12NWConnectionC5start5queueySo012OS_dispatch_D0C_tF", hook_swift_conn_start, (void **)&orig_swift_conn_start},
            {"$s7Network17NWConnectionGroupC5start5queueySo012OS_dispatch_E0C_tF", hook_swift_group_start, (void **)&orig_swift_group_start},
        };
        rebind_symbols(r, sizeof r / sizeof r[0]);
    });
}
#else
void vl_nethook_install(void) {}
#endif
