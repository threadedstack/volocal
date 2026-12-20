// G1 #3: CFStream / NSStream / CFSocket / CFHost / legacy resolver hooks (DEBUG only).
// CFNetwork's own internal connect() calls live in the dyld shared cache and cannot be rebound, so these
// hooks sit on the PUBLIC entry points an app calls: stream creators tag the stream (objc associated object,
// valid because CF streams are toll-free bridged ObjC objects), and every `open` (C and ObjC) of a tagged
// stream is refused while the guard is on, so the real open (which connects) is never called.
#include "VLNetHook.h"
#if DEBUG
#include "fishhook.h"
#include <CoreFoundation/CoreFoundation.h>
#include <CFNetwork/CFNetwork.h>
#include <objc/runtime.h>
#include <netdb.h>
#include <errno.h>
#include <string.h>
#include <arpa/inet.h>
#include <netinet/in.h>
#include <sys/socket.h>
#include <dispatch/dispatch.h>

static char kTag;

static bool name_is_local(const char *h) {
    if (!h || !*h) return true;
    if (strcmp(h, "localhost") == 0 || strcmp(h, "::1") == 0) return true;
    struct in_addr a;
    if (inet_pton(AF_INET, h, &a) == 1) return (ntohl(a.s_addr) >> 24) == 127;
    return false;
}

static bool cfstr_remote(CFStringRef s, char *buf, size_t n) {
    if (!s || !CFStringGetCString(s, buf, (CFIndex)n, kCFStringEncodingUTF8)) { strlcpy(buf, "?", n); return true; }
    return !name_is_local(buf);
}

static bool data_remote(CFDataRef d, char *buf, size_t n) {
    if (!d || CFDataGetLength(d) < (CFIndex)sizeof(struct sockaddr)) { strlcpy(buf, "?", n); return true; }
    const struct sockaddr *sa = (const struct sockaddr *)CFDataGetBytePtr(d);
    if (sa->sa_family == AF_INET) {
        const struct sockaddr_in *a = (const struct sockaddr_in *)sa;
        if ((ntohl(a->sin_addr.s_addr) >> 24) == 127) return false;
        inet_ntop(AF_INET, &a->sin_addr, buf, (socklen_t)n); return true;
    }
    if (sa->sa_family == AF_INET6) {
        const struct sockaddr_in6 *a = (const struct sockaddr_in6 *)sa;
        if (IN6_IS_ADDR_LOOPBACK(&a->sin6_addr)) return false;
        inet_ntop(AF_INET6, &a->sin6_addr, buf, (socklen_t)n); return true;
    }
    return false;   // AF_UNIX etc.
}

static void tag_obj(const void *o, const char *host) {
    if (!o) return;
    CFStringRef s = CFStringCreateWithCString(NULL, host, kCFStringEncodingUTF8);
    objc_setAssociatedObject((id)o, &kTag, (id)s, OBJC_ASSOCIATION_RETAIN);
    if (s) CFRelease(s);
}
static const char *tag_host(const void *o, char *buf, size_t n) {
    CFStringRef s = (CFStringRef)objc_getAssociatedObject((id)o, &kTag);
    if (!s) return NULL;
    if (!CFStringGetCString(s, buf, (CFIndex)n, kCFStringEncodingUTF8)) strlcpy(buf, "?", n);
    return buf;
}

// ---- stream creators ----
static void (*orig_pair_host)(CFAllocatorRef, CFStringRef, UInt32, CFReadStreamRef *, CFWriteStreamRef *);
static void hook_pair_host(CFAllocatorRef a, CFStringRef host, UInt32 port, CFReadStreamRef *r, CFWriteStreamRef *w) {
    orig_pair_host(a, host, port, r, w);
    char h[256];
    if (cfstr_remote(host, h, sizeof h)) { if (r) tag_obj(*r, h); if (w) tag_obj(*w, h); }
}
static void (*orig_pair_service)(CFAllocatorRef, CFNetServiceRef, CFReadStreamRef *, CFWriteStreamRef *);
static void hook_pair_service(CFAllocatorRef a, CFNetServiceRef s, CFReadStreamRef *r, CFWriteStreamRef *w) {
    orig_pair_service(a, s, r, w);
    if (r) tag_obj(*r, "bonjour-service"); if (w) tag_obj(*w, "bonjour-service");
}
static void (*orig_pair_peer)(CFAllocatorRef, const CFSocketSignature *, CFReadStreamRef *, CFWriteStreamRef *);
static void hook_pair_peer(CFAllocatorRef a, const CFSocketSignature *sig, CFReadStreamRef *r, CFWriteStreamRef *w) {
    orig_pair_peer(a, sig, r, w);
    char h[128];
    if (sig && data_remote(sig->address, h, sizeof h)) { if (r) tag_obj(*r, h); if (w) tag_obj(*w, h); }
}
static void (*orig_pair_cfhost)(CFAllocatorRef, CFHostRef, SInt32, CFReadStreamRef *, CFWriteStreamRef *);
static void hook_pair_cfhost(CFAllocatorRef a, CFHostRef host, SInt32 port, CFReadStreamRef *r, CFWriteStreamRef *w) {
    orig_pair_cfhost(a, host, port, r, w);
    char h[128]; const char *t = tag_host(host, h, sizeof h);
    if (!t) t = "cfhost";
    if (r) tag_obj(*r, t); if (w) tag_obj(*w, t);
}
static CFReadStreamRef (*orig_http_stream)(CFAllocatorRef, CFHTTPMessageRef);
static CFReadStreamRef hook_http_stream(CFAllocatorRef a, CFHTTPMessageRef m) {
    CFReadStreamRef s = orig_http_stream(a, m);
    CFURLRef u = m ? CFHTTPMessageCopyRequestURL(m) : NULL;
    CFStringRef host = u ? CFURLCopyHostName(u) : NULL;
    char h[256];
    if (!host || cfstr_remote(host, h, sizeof h)) { if (!host) strlcpy(h, "?", sizeof h); tag_obj(s, h); }
    if (host) CFRelease(host); if (u) CFRelease(u);
    return s;
}
static CFReadStreamRef (*orig_http_stream_streamed)(CFAllocatorRef, CFHTTPMessageRef, CFReadStreamRef);
static CFReadStreamRef hook_http_stream_streamed(CFAllocatorRef a, CFHTTPMessageRef m, CFReadStreamRef body) {
    CFReadStreamRef s = orig_http_stream_streamed(a, m, body);
    CFURLRef u = m ? CFHTTPMessageCopyRequestURL(m) : NULL;
    CFStringRef host = u ? CFURLCopyHostName(u) : NULL;
    char h[256];
    if (!host || cfstr_remote(host, h, sizeof h)) { if (!host) strlcpy(h, "?", sizeof h); tag_obj(s, h); }
    if (host) CFRelease(host); if (u) CFRelease(u);
    return s;
}

// ---- open (C) ----
static Boolean (*orig_read_open)(CFReadStreamRef);
static Boolean (*orig_write_open)(CFWriteStreamRef);
static Boolean hook_read_open(CFReadStreamRef s) {
    char h[256]; const char *t = tag_host(s, h, sizeof h);
    if (t && vl_offline_block("cfstream-open", t)) return false;
    return orig_read_open(s);
}
static Boolean hook_write_open(CFWriteStreamRef s) {
    char h[256]; const char *t = tag_host(s, h, sizeof h);
    if (t && vl_offline_block("cfstream-open", t)) return false;
    return orig_write_open(s);
}

// ---- CFSocket ----
static CFSocketError (*orig_cfsock_connect)(CFSocketRef, CFDataRef, CFTimeInterval);
static CFSocketError hook_cfsock_connect(CFSocketRef s, CFDataRef addr, CFTimeInterval t) {
    char h[128];
    if (data_remote(addr, h, sizeof h) && vl_offline_block("cfsocket-connect", h)) return kCFSocketError;
    return orig_cfsock_connect(s, addr, t);
}
static CFSocketError (*orig_cfsock_send)(CFSocketRef, CFDataRef, CFDataRef, CFTimeInterval);
static CFSocketError hook_cfsock_send(CFSocketRef s, CFDataRef addr, CFDataRef data, CFTimeInterval t) {
    char h[128];
    if (addr && data_remote(addr, h, sizeof h) && vl_offline_block("cfsocket-send", h)) return kCFSocketError;
    return orig_cfsock_send(s, addr, data, t);
}
static CFSocketRef (*orig_cfsock_sig)(CFAllocatorRef, const CFSocketSignature *, CFOptionFlags, CFSocketCallBack, const CFSocketContext *);
static CFSocketRef hook_cfsock_sig(CFAllocatorRef a, const CFSocketSignature *sig, CFOptionFlags f, CFSocketCallBack cb, const CFSocketContext *c) {
    char h[128];
    if (sig && data_remote(sig->address, h, sizeof h) && vl_offline_block("cfsocket-signature", h)) return NULL;
    return orig_cfsock_sig(a, sig, f, cb, c);
}
static CFSocketRef (*orig_cfsock_conn)(CFAllocatorRef, const CFSocketSignature *, CFOptionFlags, CFSocketCallBack, const CFSocketContext *, CFTimeInterval);
static CFSocketRef hook_cfsock_conn(CFAllocatorRef a, const CFSocketSignature *sig, CFOptionFlags f, CFSocketCallBack cb, const CFSocketContext *c, CFTimeInterval t) {
    char h[128];
    if (sig && data_remote(sig->address, h, sizeof h) && vl_offline_block("cfsocket-signature", h)) return NULL;
    return orig_cfsock_conn(a, sig, f, cb, c, t);
}

// ---- CFHost (DNS) ----
static CFHostRef (*orig_cfhost_name)(CFAllocatorRef, CFStringRef);
static CFHostRef hook_cfhost_name(CFAllocatorRef a, CFStringRef n) {
    CFHostRef h = orig_cfhost_name(a, n);
    char b[256]; if (cfstr_remote(n, b, sizeof b)) tag_obj(h, b);
    return h;
}
static CFHostRef (*orig_cfhost_addr)(CFAllocatorRef, CFDataRef);
static CFHostRef hook_cfhost_addr(CFAllocatorRef a, CFDataRef d) {
    CFHostRef h = orig_cfhost_addr(a, d);
    char b[128]; if (data_remote(d, b, sizeof b)) tag_obj(h, b);
    return h;
}
static Boolean (*orig_cfhost_resolve)(CFHostRef, CFHostInfoType, CFStreamError *);
static Boolean hook_cfhost_resolve(CFHostRef host, CFHostInfoType t, CFStreamError *err) {
    char b[256]; const char *h = tag_host(host, b, sizeof b);
    if (h && vl_offline_block("cfhost-resolve", h)) {
        if (err) { err->domain = kCFStreamErrorDomainNetDB; err->error = EAI_NONAME; }
        return false;
    }
    return orig_cfhost_resolve(host, t, err);
}

// ---- legacy resolver ----
static struct hostent *(*orig_ghbn)(const char *);
static struct hostent *hook_ghbn(const char *n) {
    if (!name_is_local(n) && vl_offline_block("gethostbyname", n)) { h_errno = HOST_NOT_FOUND; return NULL; }
    return orig_ghbn(n);
}
static struct hostent *(*orig_ghbn2)(const char *, int);
static struct hostent *hook_ghbn2(const char *n, int af) {
    if (!name_is_local(n) && vl_offline_block("gethostbyname2", n)) { h_errno = HOST_NOT_FOUND; return NULL; }
    return orig_ghbn2(n, af);
}
static int (*orig_gni)(const struct sockaddr *, socklen_t, char *, socklen_t, char *, socklen_t, int);
static int hook_gni(const struct sockaddr *sa, socklen_t sl, char *h, socklen_t hl, char *s, socklen_t sl2, int f) {
    if (!(f & NI_NUMERICHOST) && h && hl) {
        char b[INET6_ADDRSTRLEN + 8];
        bool remote = false;
        if (sa && sa->sa_family == AF_INET) { const struct sockaddr_in *a = (const struct sockaddr_in *)sa; remote = (ntohl(a->sin_addr.s_addr) >> 24) != 127; inet_ntop(AF_INET, &a->sin_addr, b, sizeof b); }
        else if (sa && sa->sa_family == AF_INET6) { const struct sockaddr_in6 *a = (const struct sockaddr_in6 *)sa; remote = !IN6_IS_ADDR_LOOPBACK(&a->sin6_addr); inet_ntop(AF_INET6, &a->sin6_addr, b, sizeof b); }
        if (remote && vl_offline_block("getnameinfo", b)) return EAI_NONAME;
    }
    return orig_gni(sa, sl, h, hl, s, sl2, f);
}

// ---- ObjC -[NSStream open] on every class that implements it ----
static void swizzle_open(const char *clsname) {
    Class cls = objc_getClass(clsname);
    if (!cls) return;
    unsigned n = 0;
    Method *list = class_copyMethodList(cls, &n);
    SEL sel = sel_registerName("open");
    for (unsigned i = 0; i < n; i++) {
        if (method_getName(list[i]) != sel) continue;
        IMP orig = method_getImplementation(list[i]);
        void (^blk)(id) = ^(id self_) {
            char h[256]; const char *t = tag_host((const void *)self_, h, sizeof h);
            if (t && vl_offline_block("nsstream-open", t)) return;
            ((void (*)(id, SEL))orig)(self_, sel);
        };
        method_setImplementation(list[i], imp_implementationWithBlock((id)blk));
    }
    free(list);
}

void vl_nethook_install_cf(void) {
    struct rebinding r[] = {
        {"CFStreamCreatePairWithSocketToHost", hook_pair_host, (void **)&orig_pair_host},
        {"CFStreamCreatePairWithSocketToNetService", hook_pair_service, (void **)&orig_pair_service},
        {"CFStreamCreatePairWithPeerSocketSignature", hook_pair_peer, (void **)&orig_pair_peer},
        {"CFStreamCreatePairWithSocketToCFHost", hook_pair_cfhost, (void **)&orig_pair_cfhost},
        {"CFReadStreamCreateForHTTPRequest", hook_http_stream, (void **)&orig_http_stream},
        {"CFReadStreamCreateForStreamedHTTPRequest", hook_http_stream_streamed, (void **)&orig_http_stream_streamed},
        {"CFReadStreamOpen", hook_read_open, (void **)&orig_read_open},
        {"CFWriteStreamOpen", hook_write_open, (void **)&orig_write_open},
        {"CFSocketConnectToAddress", hook_cfsock_connect, (void **)&orig_cfsock_connect},
        {"CFSocketSendData", hook_cfsock_send, (void **)&orig_cfsock_send},
        {"CFSocketCreateWithSocketSignature", hook_cfsock_sig, (void **)&orig_cfsock_sig},
        {"CFSocketCreateConnectedToSocketSignature", hook_cfsock_conn, (void **)&orig_cfsock_conn},
        {"CFHostCreateWithName", hook_cfhost_name, (void **)&orig_cfhost_name},
        {"CFHostCreateWithAddress", hook_cfhost_addr, (void **)&orig_cfhost_addr},
        {"CFHostStartInfoResolution", hook_cfhost_resolve, (void **)&orig_cfhost_resolve},
        {"gethostbyname", hook_ghbn, (void **)&orig_ghbn},
        {"gethostbyname2", hook_ghbn2, (void **)&orig_ghbn2},
        {"getnameinfo", hook_gni, (void **)&orig_gni},
    };
    rebind_symbols(r, sizeof r / sizeof r[0]);
    const char *classes[] = {"NSStream", "NSInputStream", "NSOutputStream", "__NSCFInputStream", "__NSCFOutputStream"};
    for (unsigned i = 0; i < sizeof classes / sizeof *classes; i++) swizzle_open(classes[i]);
}
#else
void vl_nethook_install_cf(void) {}
#endif
