/*
 * hpjbig-wifi: set up the Wi-Fi of an HP LaserJet Pro P1102w (and the other
 * P110x "w" models, and the M1217nfw/M1218nfs MFPs) from a Mac, over the USB
 * cable, the way HP's old setup tools did.
 *
 * These printers keep their settings behind HP's "LEDM" interface: plain
 * HTTP with XML bodies (GET /IoMgmt/Adapters, PUT .../Profiles/Active, ...).
 * Over the network it is the printer's own web server.  Over USB the same
 * HTTP requests travel on a vendor-specific bulk interface (class 0xff,
 * subclass/protocol 0xcc/0x00, 0x04/0x01 or 0x01/0x01 depending on the
 * model).  The requests and XML follow HPLIP's base/LedmWifi.py
 * (copyright HP Development Company, L.P.; GPL-2.0-or-later).
 *
 *   hpjbig-wifi list                      printers on USB and their interfaces
 *   hpjbig-wifi status                    Wi-Fi adapter, network and address
 *   hpjbig-wifi scan                      networks the printer can see
 *   hpjbig-wifi join SSID [--wait]        join a network (asks for the password)
 *
 * Options: --host ADDR[:PORT] talks to the printer's web server over the
 * network instead of USB; --password-stdin reads the password from stdin;
 * --pid 0xNNNN picks a USB product id; -v shows the HTTP traffic.
 *
 * Copyright (C) 2026 hpjbig contributors.  GNU GPL, version 2 or later.
 */
#define _GNU_SOURCE
#include <ctype.h>
#include <errno.h>
#include <netdb.h>
#include <poll.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/types.h>
#include <time.h>
#include <unistd.h>
#ifdef __APPLE__
#include <readpassphrase.h>
#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/IOCFPlugIn.h>
#include <IOKit/usb/IOUSBLib.h>
#endif

#define HP_VENDOR 0x03f0
#define ADAPTERS "/IoMgmt/Adapters"

static int Verbose;

static void die(const char *fmt, ...)
{
    va_list ap;
    va_start(ap, fmt);
    fprintf(stderr, "hpjbig-wifi: ");
    vfprintf(stderr, fmt, ap);
    fprintf(stderr, "\n");
    va_end(ap);
    exit(1);
}

static void vlog(const char *fmt, ...)
{
    va_list ap;
    if (!Verbose) return;
    va_start(ap, fmt);
    vfprintf(stderr, fmt, ap);
    va_end(ap);
}

/* ------------------------------------------------------------ buffers */

typedef struct { char *p; size_t len, cap; } buf_t;

static void buf_add(buf_t *b, const void *d, size_t n)
{
    if (b->len + n + 1 > b->cap) {
        b->cap = (b->len + n + 1) * 2;
        b->p = realloc(b->p, b->cap);
        if (!b->p) die("out of memory");
    }
    memcpy(b->p + b->len, d, n);
    b->len += n;
    b->p[b->len] = 0;
}

static void buf_free(buf_t *b) { free(b->p); memset(b, 0, sizeof(*b)); }

/* ------------------------------------------------------------ transports */

typedef struct xport {
    /* Send a whole request, then read the reply into *resp. */
    int (*exchange)(struct xport *, const char *req, size_t len, buf_t *resp, int timeout_s);
    void (*close)(struct xport *);
    void *ctx;
    char where[128];
} xport_t;

/* Is a reply complete?  Headers, then Content-Length bytes or the last
 * chunk.  Returns 1 when complete. */
static int reply_complete(const buf_t *r)
{
    if (!r->p) return 0;
    const char *hdr_end = strstr(r->p, "\r\n\r\n");
    if (!hdr_end) return 0;
    const char *body = hdr_end + 4;
    size_t body_len = r->len - (size_t)(body - r->p);
    /* Search headers only (case-insensitive). */
    for (const char *l = r->p; l && l < hdr_end; ) {
        const char *eol = strstr(l, "\r\n");
        if (!eol || eol > hdr_end) break;
        if (!strncasecmp(l, "Content-Length:", 15))
            return body_len >= (size_t)strtoul(l + 15, NULL, 10);
        if (!strncasecmp(l, "Transfer-Encoding:", 18) && strcasestr(l, "chunked") && strcasestr(l, "chunked") < eol)
            return body_len >= 5 && (memcmp(r->p + r->len - 5, "0\r\n\r\n", 5) == 0);
        l = eol + 2;
    }
    /* No length: a reply with a status that has no body (204, 304, ...). */
    int code = 0;
    sscanf(r->p, "HTTP/%*d.%*d %d", &code);
    return code == 204 || code == 304 || (code >= 100 && code < 200);
}

/* --- TCP: the printer's web server on the network. */

typedef struct { char host[100]; char port[8]; } tcp_ctx;

static int tcp_exchange(xport_t *x, const char *req, size_t len, buf_t *resp, int timeout_s)
{
    tcp_ctx *c = x->ctx;
    struct addrinfo hints = {0}, *ai = NULL;
    hints.ai_socktype = SOCK_STREAM;
    int e = getaddrinfo(c->host, c->port, &hints, &ai);
    if (e) { fprintf(stderr, "hpjbig-wifi: %s: %s\n", c->host, gai_strerror(e)); return -1; }
    int fd = -1;
    for (struct addrinfo *a = ai; a; a = a->ai_next) {
        fd = socket(a->ai_family, a->ai_socktype, a->ai_protocol);
        if (fd < 0) continue;
        if (connect(fd, a->ai_addr, a->ai_addrlen) == 0) break;
        close(fd); fd = -1;
    }
    freeaddrinfo(ai);
    if (fd < 0) { fprintf(stderr, "hpjbig-wifi: cannot connect to %s:%s\n", c->host, c->port); return -1; }
    size_t off = 0;
    while (off < len) {
        ssize_t n = write(fd, req + off, len - off);
        if (n <= 0) { close(fd); return -1; }
        off += (size_t)n;
    }
    time_t deadline = time(NULL) + timeout_s;
    char tmp[4096];
    while (!reply_complete(resp)) {
        struct pollfd p = { fd, POLLIN, 0 };
        int left = (int)(deadline - time(NULL));
        if (left <= 0 || poll(&p, 1, left * 1000) <= 0) break;
        ssize_t n = read(fd, tmp, sizeof(tmp));
        if (n <= 0) break;
        buf_add(resp, tmp, (size_t)n);
    }
    close(fd);
    return resp->len ? 0 : -1;
}

static void tcp_close(xport_t *x) { free(x->ctx); }

static int open_tcp(xport_t *x, const char *spec)
{
    tcp_ctx *c = calloc(1, sizeof(*c));
    if (!c) die("out of memory");
    snprintf(c->port, sizeof(c->port), "80");
    const char *colon = strrchr(spec, ':');
    if (colon && !strchr(colon, ']') && strchr(spec, ':') == colon) {
        snprintf(c->host, sizeof(c->host), "%.*s", (int)(colon - spec), spec);
        snprintf(c->port, sizeof(c->port), "%s", colon + 1);
    } else {
        snprintf(c->host, sizeof(c->host), "%s", spec);
    }
    x->ctx = c;
    x->exchange = tcp_exchange;
    x->close = tcp_close;
    snprintf(x->where, sizeof(x->where), "%s:%s (network)", c->host, c->port);
    return 0;
}

/* --- USB (macOS): the vendor-specific HTTP interface. */

/* Vendor interfaces that carry LEDM HTTP, in the order HPLIP tries them. */
#ifdef __APPLE__
static const struct { int sub, proto; const char *what; } LedmIfs[] = {
    { 0xcc, 0x00, "LEDM" },
    { 0x04, 0x01, "EWS-LEDM" },
    { 0x01, 0x01, "EWS" },
    { 0x02, 0x10, "Marvell EWS" },
};
#define N_LEDM_IFS (sizeof(LedmIfs) / sizeof(LedmIfs[0]))

typedef IOUSBInterfaceInterface300 **usbif_t;
typedef struct { usbif_t intf; UInt8 in, out; } usb_ctx;

static int cfnum(io_service_t s, const char *key)
{
    int v = -1;
    CFStringRef k = CFStringCreateWithCString(NULL, key, kCFStringEncodingUTF8);
    CFTypeRef t = IORegistryEntryCreateCFProperty(s, k, NULL, 0);
    CFRelease(k);
    if (t && CFGetTypeID(t) == CFNumberGetTypeID())
        CFNumberGetValue((CFNumberRef)t, kCFNumberIntType, &v);
    if (t) CFRelease(t);
    return v;
}

/* A string property of the device itself, under its current name or the
   older one ("kUSBProductString", then "USB Product Name"). */
static void cfstr(io_service_t s, const char *key, const char *old_key, char *out, size_t n)
{
    out[0] = 0;
    for (int i = 0; i < 2 && !out[0]; i++) {
        CFStringRef k = CFStringCreateWithCString(NULL, i ? old_key : key, kCFStringEncodingUTF8);
        CFTypeRef t = IORegistryEntryCreateCFProperty(s, k, NULL, 0);
        CFRelease(k);
        if (t && CFGetTypeID(t) == CFStringGetTypeID())
            CFStringGetCString((CFStringRef)t, out, (CFIndex)n, kCFStringEncodingUTF8);
        if (t) CFRelease(t);
    }
}
#define PRODUCT_NAME(d, buf) cfstr(d, "kUSBProductString", "USB Product Name", buf, sizeof(buf))
#define SERIAL_NUMBER(d, buf) cfstr(d, "kUSBSerialNumberString", "USB Serial Number", buf, sizeof(buf))

static void usb_drain(usb_ctx *c)
{
    /* Throw away anything left over from an earlier session. */
    char tmp[1024];
    for (int i = 0; i < 16; i++) {
        UInt32 n = sizeof(tmp);
        if ((*c->intf)->ReadPipeTO(c->intf, c->in, tmp, &n, 300, 300) != kIOReturnSuccess || n == 0)
            break;
        vlog("(discarded %u stale bytes)\n", (unsigned)n);
    }
}

static int usb_exchange(xport_t *x, const char *req, size_t len, buf_t *resp, int timeout_s)
{
    usb_ctx *c = x->ctx;
    IOReturn r = (*c->intf)->WritePipeTO(c->intf, c->out, (void *)req, (UInt32)len, 2000, 10000);
    if (r != kIOReturnSuccess) {
        fprintf(stderr, "hpjbig-wifi: USB write failed (0x%x)\n", r);
        return -1;
    }
    time_t deadline = time(NULL) + timeout_s;
    char tmp[16384];
    while (!reply_complete(resp) && time(NULL) < deadline) {
        UInt32 n = sizeof(tmp);
        r = (*c->intf)->ReadPipeTO(c->intf, c->in, tmp, &n, 2000, 4000);
        if (r == kIOUSBTransactionTimeout || r == kIOReturnTimeout)
            continue;                      /* the printer is still working */
        if (r == kIOUSBPipeStalled) (*c->intf)->ClearPipeStallBothEnds(c->intf, c->in);
        if (r != kIOReturnSuccess) { fprintf(stderr, "hpjbig-wifi: USB read failed (0x%x)\n", r); break; }
        if (n) buf_add(resp, tmp, n);
    }
    return resp->len ? 0 : -1;
}

static void usb_close(xport_t *x)
{
    usb_ctx *c = x->ctx;
    (*c->intf)->USBInterfaceClose(c->intf);
    (*c->intf)->Release(c->intf);
    free(c);
}

/* Walk HP devices; for each vendor LEDM interface call fn.  fn returns 1 to
 * stop.  Returns the number of HP printers seen. */
typedef int (*if_fn)(io_service_t dev, io_service_t intf, int which, void *arg);

/* Every USB device is listed and the HP ones picked by their idVendor
   property: IOKit's USB matching does not accept idVendor on its own as a
   matching key, so a match on it finds nothing.  When all_devices is set,
   the other USB devices are printed too (for 'list --all'). */
static int walk_hp(int want_pid, if_fn fn, void *arg, int print, int all_devices)
{
    io_iterator_t it;
    if (IOServiceGetMatchingServices(MACH_PORT_NULL, IOServiceMatching("IOUSBHostDevice"), &it) != KERN_SUCCESS)
        return 0;
    int seen = 0, stop = 0;
    io_service_t dev;
    while (!stop && (dev = IOIteratorNext(it))) {
        int vid = cfnum(dev, "idVendor"), pid = cfnum(dev, "idProduct");
        char name[128], serial[64];
        PRODUCT_NAME(dev, name);
        if (vid != HP_VENDOR) {
            if (all_devices)
                printf("(not HP) %s (USB %04x:%04x)\n", name[0] ? name : "USB device", vid & 0xffff, pid & 0xffff);
            IOObjectRelease(dev);
            continue;
        }
        if (want_pid >= 0 && pid != want_pid) { IOObjectRelease(dev); continue; }
        SERIAL_NUMBER(dev, serial);
        seen++;
        if (print) printf("%s (USB 03f0:%04x, serial %s)\n", name[0] ? name : "HP device", pid, serial[0] ? serial : "?");
        /* The interfaces hang below the device, directly or under the
           driver that configured it, so look at every level below it. */
        io_iterator_t kids;
        if (IORegistryEntryCreateIterator(dev, kIOServicePlane, kIORegistryIterateRecursively, &kids) == KERN_SUCCESS) {
            io_service_t k;
            while (!stop && (k = IOIteratorNext(kids))) {
                if (IOObjectConformsTo(k, "IOUSBHostInterface")) {
                    int cl = cfnum(k, "bInterfaceClass"), sc = cfnum(k, "bInterfaceSubClass"),
                        pr = cfnum(k, "bInterfaceProtocol"), num = cfnum(k, "bInterfaceNumber");
                    int which = -1;
                    for (unsigned i = 0; cl == 0xff && i < N_LEDM_IFS; i++)
                        if (sc == LedmIfs[i].sub && pr == LedmIfs[i].proto) which = (int)i;
                    if (print)
                        printf("   interface %d: class %02x/%02x/%02x%s%s\n", num, cl, sc, pr,
                               cl == 7 ? "  printer" : "", which >= 0 ? "  settings (HTTP)" : "");
                    if (fn && which >= 0) stop = fn(dev, k, which, arg);
                }
                IOObjectRelease(k);
            }
            IOObjectRelease(kids);
        }
        IOObjectRelease(dev);
    }
    IOObjectRelease(it);
    return seen;
}

typedef struct { io_service_t intf; int which; char name[128]; } pick_t;

static int pick_first(io_service_t dev, io_service_t intf, int which, void *arg)
{
    pick_t *p = arg;
    if (p->intf && which >= p->which) return 0;      /* keep the preferred kind */
    if (p->intf) IOObjectRelease(p->intf);
    IOObjectRetain(intf);
    p->intf = intf;
    p->which = which;
    PRODUCT_NAME(dev, p->name);
    return 0;
}

static int open_usb(xport_t *x, int pid)
{
    pick_t p = { 0, 99, "" };
    int seen = walk_hp(pid, pick_first, &p, 0, 0);
    if (!p.intf) {
        if (!seen) die("no HP printer found on USB.  Connect the printer with a USB cable and turn it on; 'hpjbig-wifi list --all' shows every USB device.");
        die("the HP printer on USB has no settings interface; this tool works with the LaserJet Pro P1100w series and other models HP set up over USB.  'hpjbig-wifi list' shows what it has.");
    }
    IOCFPlugInInterface **plug = NULL;
    SInt32 score;
    kern_return_t kr = IOCreatePlugInInterfaceForService(p.intf, kIOUSBInterfaceUserClientTypeID,
                                                         kIOCFPlugInInterfaceID, &plug, &score);
    IOObjectRelease(p.intf);
    if (kr != KERN_SUCCESS || !plug) die("cannot reach the printer's USB interface (0x%x)", kr);
    usbif_t intf = NULL;
    (*plug)->QueryInterface(plug, CFUUIDGetUUIDBytes(kIOUSBInterfaceInterfaceID300), (LPVOID *)&intf);
    (*plug)->Release(plug);
    if (!intf) die("cannot use the printer's USB interface");
    IOReturn r = (*intf)->USBInterfaceOpen(intf);
    if (r == kIOReturnExclusiveAccess)
        die("another program is using the printer's settings interface.  Quit HP or other printer utilities and try again.");
    if (r != kIOReturnSuccess) die("cannot open the printer's USB interface (0x%x)", r);
    usb_ctx *c = calloc(1, sizeof(*c));
    c->intf = intf;
    UInt8 neps = 0;
    (*intf)->GetNumEndpoints(intf, &neps);
    for (UInt8 i = 1; i <= neps; i++) {
        UInt8 dir, num, type, interval;
        UInt16 maxp;
        if ((*intf)->GetPipeProperties(intf, i, &dir, &num, &type, &maxp, &interval) != kIOReturnSuccess) continue;
        if (type != kUSBBulk) continue;
        if (dir == kUSBIn && !c->in) c->in = i;
        if (dir == kUSBOut && !c->out) c->out = i;
    }
    if (!c->in || !c->out) die("the printer's settings interface has no bulk pipes");
    x->ctx = c;
    x->exchange = usb_exchange;
    x->close = usb_close;
    snprintf(x->where, sizeof(x->where), "%s (USB, %s interface)", p.name[0] ? p.name : "HP printer", LedmIfs[p.which].what);
    usb_drain(c);
    return 0;
}

static int cmd_list(int pid, int all)
{
    if (!walk_hp(pid, NULL, NULL, 1, all)) {
        printf("No HP printer found on USB.%s\n", all ? "" : "  'hpjbig-wifi list --all' shows every USB device.");
        return 1;
    }
    return 0;
}
#else
static int open_usb(xport_t *x, int pid)
{
    (void)x; (void)pid;
    die("USB needs macOS; use --host ADDRESS to reach the printer over the network");
    return -1;
}
static int cmd_list(int pid, int all) { (void)pid; (void)all; die("listing USB printers needs macOS"); return 1; }
#endif

/* ------------------------------------------------------------ HTTP */

/* A copy of s with the text of every element whose name speaks of a key or
 * password replaced by "(hidden)", so verbose logs never show a password. */
static char *redact_secrets(const char *s, size_t n)
{
    char *o = malloc(n + 1 + 64), *w = o;
    size_t cap = n + 64, i = 0;
    if (!o) die("out of memory");
    while (i < n) {
        if ((size_t)(w - o) + 16 >= cap) {
            size_t off = (size_t)(w - o);
            cap *= 2;
            o = realloc(o, cap + 1);
            if (!o) die("out of memory");
            w = o + off;
        }
        char c = s[i];
        *w++ = c;
        if (c != '<' || i + 1 >= n || s[i + 1] == '/') { i++; continue; }
        size_t q = i + 1;
        while (q < n && s[q] != '>') q++;
        if (q >= n) { i++; continue; }
        size_t ne = i + 1;
        while (ne < q && !isspace((unsigned char)s[ne]) && s[ne] != '/') ne++;
        char name[128];
        size_t nl = ne - (i + 1);
        if (nl >= sizeof(name)) nl = sizeof(name) - 1;
        for (size_t k = 0; k < nl; k++) name[k] = (char)tolower((unsigned char)s[i + 1 + k]);
        name[nl] = 0;
        const char *local = strrchr(name, ':');
        local = local ? local + 1 : name;
        size_t tl = q - i;            /* bytes after '<' up to and with '>' */
        while ((size_t)(w - o) + tl + 16 >= cap) {
            size_t off = (size_t)(w - o);
            cap *= 2;
            o = realloc(o, cap + 1);
            if (!o) die("out of memory");
            w = o + off;
        }
        memcpy(w, s + i + 1, tl);
        w += tl;
        i = q + 1;
        int secret = strstr(local, "passphrase") || strstr(local, "password") || strstr(local, "key")
                     || strstr(local, "psk") || strstr(local, "secret");
        if (secret && s[q - 1] != '/' && i < n && s[i] != '<') {
            while (i < n && s[i] != '<') i++;
            memcpy(w, "(hidden)", 8);
            w += 8;
        }
    }
    *w = 0;
    return o;
}

/* What a refusal says, in one short line: the reply's text without markup. */
static void reply_reason(const char *b, size_t n, char *out, size_t size)
{
    size_t o = 0;
    int in_tag = 0, space = 0;
    for (size_t i = 0; i < n && o + 2 < size && o < 160; i++) {
        unsigned char c = (unsigned char)b[i];
        if (c == '<') { in_tag = 1; continue; }
        if (c == '>') { in_tag = 0; space = 1; continue; }
        if (in_tag) continue;
        if (c <= 32 || c >= 127) { space = 1; continue; }
        if (space && o) out[o++] = ' ';
        space = 0;
        out[o++] = (char)c;
    }
    out[o] = 0;
}

typedef struct { int code; buf_t raw; const char *body; size_t body_len; buf_t dechunked; } reply_t;

static void reply_free(reply_t *r) { buf_free(&r->raw); buf_free(&r->dechunked); }

static int http(xport_t *x, const char *method, const char *uri, const char *xml, reply_t *out, int timeout_s)
{
    memset(out, 0, sizeof(*out));
    char *req = NULL;
    size_t blen = xml ? strlen(xml) : 0;
    int n = asprintf(&req,
        "%s %s HTTP/1.1\r\nHost: localhost\r\nUser-Agent: hpjbig-wifi\r\n"
        "Content-Type: text/xml; charset=utf-8\r\nContent-Length: %zu\r\n\r\n%s",
        method, uri, blen, xml ? xml : "");
    if (n < 0) die("out of memory");
    vlog(">>> %s %s\n", method, uri);
    if (xml && Verbose) {                       /* never log a password */
        char *r = redact_secrets(xml, strlen(xml));
        vlog("%s\n", r);
        free(r);
    }
    int r = x->exchange(x, req, (size_t)n, &out->raw, timeout_s);
    free(req);
    if (r < 0 || !out->raw.p) { out->code = -1; return -1; }
    if (sscanf(out->raw.p, "HTTP/%*d.%*d %d", &out->code) != 1) out->code = -1;
    const char *hdr_end = strstr(out->raw.p, "\r\n\r\n");
    const char *body = hdr_end ? hdr_end + 4 : out->raw.p + out->raw.len;
    size_t body_len = out->raw.len - (size_t)(body - out->raw.p);
    int chunked = hdr_end && strcasestr(out->raw.p, "chunked") && strcasestr(out->raw.p, "chunked") < hdr_end;
    if (chunked) {
        const char *p = body, *end = body + body_len;
        while (p < end) {
            char *eol;
            unsigned long sz = strtoul(p, &eol, 16);
            const char *data = strstr(eol, "\r\n");
            if (!data || sz == 0) break;
            data += 2;
            if (data + sz > end) sz = (unsigned long)(end - data);
            buf_add(&out->dechunked, data, sz);
            p = data + sz + 2;
        }
        out->body = out->dechunked.p ? out->dechunked.p : "";
        out->body_len = out->dechunked.len;
    } else {
        out->body = body;
        out->body_len = body_len;
    }
    vlog("<<< %d (%zu bytes)\n", out->code, out->body_len);
    if (Verbose > 1) {
        char *r = redact_secrets(out->body, out->body_len);
        vlog("%s\n", r);
        free(r);
    }
    return 0;
}

/* GET with HPLIP's retries: 202 means "working on it, ask again". */
static int http_get(xport_t *x, const char *uri, reply_t *out, int timeout_s)
{
    for (int attempt = 0; attempt < 40; attempt++) {
        http(x, "GET", uri, NULL, out, timeout_s);
        if (out->code == 200) return 200;
        if (out->code != 202 && attempt >= 1) return out->code;
        reply_free(out);
        sleep(1);
    }
    return out->code;
}

/* ------------------------------------------------------------ tiny XML */

/* Find the next element whose local name is `local` (any namespace prefix)
 * in [s, end).  Sets in and in_end to its content.  Returns the position
 * after the element, or NULL. */
static const char *xml_elem(const char *s, const char *end, const char *local,
                            const char **in, const char **in_end)
{
    size_t ll = strlen(local);
    for (const char *p = s; p && p < end; p++) {
        p = memchr(p, '<', (size_t)(end - p));
        if (!p) return NULL;
        const char *q = p + 1;
        if (*q == '/' || *q == '?' || *q == '!') continue;
        const char *name = q;
        while (q < end && !isspace((unsigned char)*q) && *q != '>' && *q != '/') q++;
        const char *colon = memchr(name, ':', (size_t)(q - name));
        const char *lname = colon ? colon + 1 : name;
        if ((size_t)(q - lname) != ll || memcmp(lname, local, ll)) continue;
        const char *gt = memchr(q, '>', (size_t)(end - q));
        if (!gt) return NULL;
        if (gt[-1] == '/') { *in = *in_end = gt; return gt + 1; }   /* <x/> */
        /* closing tag: "</" + same qualified name + ">" */
        size_t qn = (size_t)(q - name);
        for (const char *c = gt + 1; c && c < end; c++) {
            c = memmem(c, (size_t)(end - c), "</", 2);
            if (!c) return NULL;
            if ((size_t)(end - c) >= qn + 3 && !memcmp(c + 2, name, qn) && c[2 + qn] == '>') {
                *in = gt + 1;
                *in_end = c;
                return c + 3 + qn;
            }
        }
        return NULL;
    }
    return NULL;
}

/* Text of the first element named `local` inside [s, end), trimmed. */
static int xml_text(const char *s, const char *end, const char *local, char *out, size_t n)
{
    const char *a, *b;
    out[0] = 0;
    if (!xml_elem(s, end, local, &a, &b)) return 0;
    while (a < b && isspace((unsigned char)*a)) a++;
    while (b > a && isspace((unsigned char)b[-1])) b--;
    if (memchr(a, '<', (size_t)(b - a))) return 0;
    snprintf(out, n, "%.*s", (int)(b - a), a);
    return 1;
}

/* LEDM sends SSIDs as hex.  Decode when it looks like hex. */
static void unhex(const char *in, char *out, size_t n)
{
    size_t l = strlen(in);
    int hex = l > 0 && l % 2 == 0;
    for (size_t i = 0; hex && i < l; i++) hex = isxdigit((unsigned char)in[i]);
    if (!hex) { snprintf(out, n, "%s", in); return; }
    size_t o = 0;
    for (size_t i = 0; i + 1 < l && o + 1 < n; i += 2) {
        unsigned v;
        sscanf(in + i, "%2x", &v);
        out[o++] = (v >= 0x20 && v != 0x7f) ? (char)v : '?';
    }
    out[o] = 0;
}

static char *tohex(const char *s)
{
    size_t l = strlen(s);
    char *o = malloc(l * 2 + 1);
    if (!o) die("out of memory");
    for (size_t i = 0; i < l; i++) sprintf(o + 2 * i, "%02x", (unsigned char)s[i]);
    o[l * 2] = 0;
    return o;
}

/* Values that go back into XML must be plain words. */
static void word_only(char *s)
{
    for (char *p = s; *p; p++)
        if (!isalnum((unsigned char)*p) && *p != '-' && *p != '_') { *p = 0; break; }
}

/* ------------------------------------------------------------ LEDM */

typedef struct { char name[64], type[64], power[16]; } adapter_t;

static int find_wifi_adapter(xport_t *x, adapter_t *ad)
{
    reply_t r;
    int code = http_get(x, ADAPTERS, &r, 30);
    if (code != 200) {
        reply_free(&r);
        fprintf(stderr, "hpjbig-wifi: the printer did not list its network adapters (HTTP %d)\n", code);
        return -1;
    }
    const char *p = r.body, *end = r.body + r.body_len, *a, *b;
    int found = 0;
    while ((p = xml_elem(p, end, "Adapter", &a, &b))) {
        adapter_t t;
        memset(&t, 0, sizeof(t));
        xml_text(a, b, "Name", t.name, sizeof(t.name));
        xml_text(a, b, "DeviceConnectivityPortType", t.type, sizeof(t.type));
        xml_text(a, b, "Power", t.power, sizeof(t.power));
        vlog("adapter %s type %s power %s\n", t.name, t.type, t.power);
        if (!strcasecmp(t.type, "wifiEmbedded") || !strcasecmp(t.type, "wifiAccessory")) {
            *ad = t;
            word_only(ad->name);
            found = 1;
            break;
        }
    }
    reply_free(&r);
    if (!found) fprintf(stderr, "hpjbig-wifi: the printer reports no Wi-Fi adapter\n");
    return found ? 0 : -1;
}

static void set_power(xport_t *x, const adapter_t *ad, const char *state)
{
    static const char *payloads[] = {
        "<?xml version=\"1.0\" encoding=\"UTF-8\"?><io:Adapters xmlns:io=\"http://www.hp.com/schemas/imaging/con/ledm/iomgmt/2008/11/30\" xmlns:dd=\"http://www.hp.com/schemas/imaging/con/dictionaries/1.0/\"><io:Adapter><io:HardwareConfig><dd:Power>%s</dd:Power></io:HardwareConfig></io:Adapter></io:Adapters>",
        "<?xml version=\"1.0\" encoding=\"UTF-8\" ?><io:Adapter xmlns:xsi=\"http://www.w3.org/2001/XMLSchema-instance\" xmlns:io=\"http://www.hp.com/schemas/imaging/con/ledm/iomgmt/2008/11/30\" xmlns:dd=\"http://www.hp.com/schemas/imaging/con/dictionaries/1.0/\" xmlns:wifi=\"http://www.hp.com/schemas/imaging/con/wifi/2009/06/26\"><io:HardwareConfig><dd:Power>%s</dd:Power></io:HardwareConfig></io:Adapter>",
    };
    char uri[160];
    snprintf(uri, sizeof(uri), ADAPTERS "/%s", ad->name);
    for (int i = 0; i < 2; i++) {
        char *xml;
        if (asprintf(&xml, payloads[i], state) < 0) die("out of memory");
        reply_t r;
        http(x, "PUT", uri, xml, &r, 60);
        free(xml);
        int code = r.code;
        reply_free(&r);
        if (code == 200 || code == 204) return;
    }
    fprintf(stderr, "hpjbig-wifi: could not turn the Wi-Fi radio %s; trying anyway\n", state);
}

typedef struct { char ssid[100], mode[32], enc[32], dbm[16], strength[8], channel[8]; } net_t;

static int scan(xport_t *x, const adapter_t *ad, net_t *nets, int max)
{
    char uri[160];
    snprintf(uri, sizeof(uri), ADAPTERS "/%s/WifiNetworks", ad->name);
    reply_t r;
    int code = http_get(x, uri, &r, 40);
    if (code != 200) {
        reply_free(&r);
        fprintf(stderr, "hpjbig-wifi: the network scan failed (HTTP %d)\n", code);
        return -1;
    }
    const char *p = r.body, *end = r.body + r.body_len, *a, *b;
    int n = 0;
    while (n < max && (p = xml_elem(p, end, "WifiNetwork", &a, &b))) {
        net_t *t = &nets[n];
        char raw[256];
        memset(t, 0, sizeof(*t));
        xml_text(a, b, "SSID", raw, sizeof(raw));
        unhex(raw, t->ssid, sizeof(t->ssid));
        xml_text(a, b, "CommunicationMode", t->mode, sizeof(t->mode));
        xml_text(a, b, "EncryptionType", t->enc, sizeof(t->enc));
        xml_text(a, b, "dBm", t->dbm, sizeof(t->dbm));
        xml_text(a, b, "SignalStrength", t->strength, sizeof(t->strength));
        xml_text(a, b, "Channel", t->channel, sizeof(t->channel));
        word_only(t->mode);
        word_only(t->enc);
        if (t->ssid[0]) n++;
    }
    reply_free(&r);
    return n;
}

typedef struct { char ssid[100], ip[64], mask[64], gw[64], method[32], host[100], enc[32], auth[32], source[32]; } status_t;

static int usable_ip(const char *ip)
{
    return ip[0] && strcmp(ip, "0.0.0.0") && strncmp(ip, "169.254.", 8) && strcmp(ip, "::");
}
static int nonzero(const char *v) { return v[0] && strcmp(v, "0.0.0.0"); }
static int nonempty(const char *v) { return v[0] != 0; }

/* The text of the first leaf element in [s, end) whose local name is one of
 * the NULL-terminated `names` (any case) and whose text passes ok(). */
static int first_leaf(const char *s, const char *end, const char *const *names,
                      int (*ok)(const char *), char *out, size_t n)
{
    out[0] = 0;
    for (const char *p = s; p && p < end; p++) {
        p = memchr(p, '<', (size_t)(end - p));
        if (!p) break;
        const char *q = p + 1;
        if (q >= end || *q == '/' || *q == '?' || *q == '!') continue;
        const char *name = q;
        while (q < end && !isspace((unsigned char)*q) && *q != '>' && *q != '/') q++;
        const char *colon = memchr(name, ':', (size_t)(q - name));
        const char *lname = colon ? colon + 1 : name;
        size_t ll = (size_t)(q - lname);
        int match = 0;
        for (int i = 0; names[i] && !match; i++)
            match = strlen(names[i]) == ll && !strncasecmp(lname, names[i], ll);
        if (!match) continue;
        const char *gt = memchr(q, '>', (size_t)(end - q));
        if (!gt || gt[-1] == '/') continue;
        const char *a = gt + 1, *b = memchr(a, '<', (size_t)(end - a));
        if (!b) b = end;
        while (a < b && isspace((unsigned char)*a)) a++;
        while (b > a && isspace((unsigned char)b[-1])) b--;
        snprintf(out, n, "%.*s", (int)(b - a < 100 ? b - a : 100), a);
        if (ok(out)) return 1;
    }
    out[0] = 0;
    return 0;
}

/* Looks a name up (HOSTNAME.local goes to Bonjour on macOS); IPv4 only. */
static int lookup_ipv4(const char *name, char *out, size_t n)
{
    struct addrinfo hints, *res = NULL;
    memset(&hints, 0, sizeof(hints));
    hints.ai_family = AF_INET;
    hints.ai_socktype = SOCK_STREAM;
    out[0] = 0;
    if (getaddrinfo(name, NULL, &hints, &res) || !res) return 0;
    int ok = !getnameinfo(res->ai_addr, res->ai_addrlen, out, (socklen_t)n, NULL, 0, NI_NUMERICHOST);
    freeaddrinfo(res);
    return ok && usable_ip(out);
}

static void take_ip(status_t *st, const char *b, const char *end, const char *source)
{
    static const char *const ipn[] = { "IPv4Address", "IPAddress", NULL };
    static const char *const maskn[] = { "SubnetMask", NULL };
    static const char *const gwn[] = { "DefaultGateway", NULL };
    static const char *const methn[] = { "ConfigMethod", "IPConfigMethod", NULL };
    char ip[64];
    if (usable_ip(st->ip) || !first_leaf(b, end, ipn, usable_ip, ip, sizeof(ip))) return;
    snprintf(st->ip, sizeof(st->ip), "%s", ip);
    snprintf(st->source, sizeof(st->source), "%s", source);
    first_leaf(b, end, maskn, nonzero, st->mask, sizeof(st->mask));
    first_leaf(b, end, gwn, nonzero, st->gw, sizeof(st->gw));
    first_leaf(b, end, methn, nonempty, st->method, sizeof(st->method));
}

/* Where the printer is on the network.  Printers differ in which resource
 * carries the live address (the adapter's Protocols, the saved profile, or
 * DevMgmt's IOConfigDyn), so every one is read and the first usable address
 * wins; an empty or 0.0.0.0 entry never hides a good one.  If none has one,
 * the printer's Bonjour name (HOSTNAME.local) is looked up. */
static void get_status(xport_t *x, const adapter_t *ad, status_t *st)
{
    char uri[200], raw[256];
    reply_t prof, r;
    memset(st, 0, sizeof(*st));
    snprintf(uri, sizeof(uri), ADAPTERS "/%s/Profiles/Active", ad->name);
    int have_prof = http_get(x, uri, &prof, 30) == 200;
    if (have_prof) {
        const char *a, *b;
        if (xml_elem(prof.body, prof.body + prof.body_len, "WifiProfile", &a, &b)) {
            if (xml_text(a, b, "SSID", raw, sizeof(raw))) unhex(raw, st->ssid, sizeof(st->ssid));
            xml_text(a, b, "EncryptionType", st->enc, sizeof(st->enc));
            xml_text(a, b, "AuthenticationMode", st->auth, sizeof(st->auth));
            word_only(st->enc);
            word_only(st->auth);
        }
    }
    snprintf(uri, sizeof(uri), ADAPTERS "/%s/Protocols", ad->name);
    if (http_get(x, uri, &r, 30) == 200) take_ip(st, r.body, r.body + r.body_len, "Protocols");
    reply_free(&r);
    if (have_prof) take_ip(st, prof.body, prof.body + prof.body_len, "Profiles/Active");
    reply_free(&prof);
    if (!usable_ip(st->ip)) {
        if (http_get(x, "/DevMgmt/IOConfigDyn.xml", &r, 30) == 200)
            take_ip(st, r.body, r.body + r.body_len, "IOConfigDyn");
        reply_free(&r);
    }
    if (http_get(x, "/IoMgmt/IoConfig.xml", &r, 30) == 200) {
        static const char *const hn[] = { "Hostname", NULL };
        first_leaf(r.body, r.body + r.body_len, hn, nonempty, st->host, sizeof(st->host));
    }
    reply_free(&r);
    if (!usable_ip(st->ip) && st->host[0]) {
        char name[128], ip[64];
        snprintf(name, sizeof(name), "%s.local", st->host);
        if (lookup_ipv4(name, ip, sizeof(ip))) {
            snprintf(st->ip, sizeof(st->ip), "%s", ip);
            snprintf(st->source, sizeof(st->source), "Bonjour");
        }
    }
}

/* The printer's own diagnosis of its Wi-Fi connection (VsaCodes.xml), as
 * HPLIP's wifi setup reads it (getVSACodes). */
typedef struct { char rule[8], sev[16]; } vsa_t;

static int get_vsa(xport_t *x, const adapter_t *ad, vsa_t *v, int max)
{
    char uri[200];
    reply_t r;
    int n = 0;
    snprintf(uri, sizeof(uri), ADAPTERS "/%s/VsaCodes.xml", ad->name);
    if (http_get(x, uri, &r, 15) == 200) {
        const char *p = r.body, *end = r.body + r.body_len, *a, *b;
        while (n < max && (p = xml_elem(p, end, "VsaCode", &a, &b))) {
            memset(&v[n], 0, sizeof(v[n]));
            xml_text(a, b, "RuleNumber", v[n].rule, sizeof(v[n].rule));
            xml_text(a, b, "Severity", v[n].sev, sizeof(v[n].sev));
            word_only(v[n].rule);
            word_only(v[n].sev);
            if (v[n].rule[0]) n++;
        }
    }
    reply_free(&r);
    return n;
}

/* HPLIP's explanation of each code (base/strings.py, vsa_NNN), in our own words. */
static const char *vsa_text(int n)
{
    switch (n) {
    case 0: return "An Ethernet cable is plugged in, which keeps the printer off Wi-Fi.";
    case 1: return "Your network was found, but an Ethernet cable is plugged in, which keeps the printer off Wi-Fi.";
    case 2: return "The printer's Wi-Fi radio is off.";
    case 3: return "The router is not broadcasting its network name.";
    case 4: return "The printer's Wi-Fi adapter is not working properly (possibly a hardware problem).";
    case 100: return "The router may be filtering by MAC or IP address; allow the printer there.";
    case 101: return "The router's security settings don't match the ones saved in the printer.";
    case 200: return "The saved network has a router's factory-default name; another router may have the same name.";
    case 201: return "The printer cannot find the saved network. Is the router on and within reach?";
    case 202: return "No other device was found on the ad hoc network.";
    case 203: return "Check that the network name matches exactly (names are case sensitive).";
    case 204: return "The saved network name is empty.";
    case 300: case 301: case 302: case 303: return "The printer uses a compatibility setting for older Wi-Fi devices.";
    case 400: return "The Wi-Fi signal is weak (below -85 dBm), so the connection may be unstable.";
    case 401: return "The network was found, but its signal is too weak (below -85 dBm) to connect.";
    case 500: return "Several access points share this network name; the printer uses the strongest.";
    case 501: return "Several access points share this network name, and some have different security settings.";
    case 600: return "The WEP key doesn't match the router's.";
    case 601: return "The network uses WEP, but no data has arrived yet. Try again in a few seconds.";
    case 602: return "The WEP key index doesn't match the router's.";
    case 603: return "The router wants a WPA password, and the one saved in the printer doesn't match it.";
    case 604: return "The WEP authentication method is not the default.";
    case 605: return "The WPA encryption method is not the default.";
    case 606: return "The WPA authentication method is not the default.";
    }
    return "No description known for this code.";
}

/* Codes that mean the printer will not connect until the settings change. */
static int vsa_blocks(const vsa_t *v)
{
    static const int b[] = { 0, 2, 4, 101, 204, 600, 602, 603 };
    char *e;
    long n = strtol(v->rule, &e, 10);
    if (*e) return 0;
    for (size_t i = 0; i < sizeof(b) / sizeof(b[0]); i++) if (b[i] == n) return 1;
    return 0;
}

static void print_vsa(const vsa_t *v, int n)
{
    for (int i = 0; i < n; i++) {
        char *e;
        long k = strtol(v[i].rule, &e, 10);
        char num[16];
        if (*e || k < 0) snprintf(num, sizeof(num), "%s", v[i].rule); else snprintf(num, sizeof(num), "%03ld", k);
        printf("%s%s (VSA%s%s%s)\n", i == 0 ? "Printer says:  " : "               ",
               vsa_text(*e ? -1 : (int)k), num, v[i].sev[0] ? ", " : "", v[i].sev);
    }
}

/* ------------------------------------------------------------ commands */

static int cmd_status(xport_t *x)
{
    adapter_t ad;
    if (find_wifi_adapter(x, &ad)) return 1;
    status_t st;
    get_status(x, &ad, &st);
    printf("Printer:       %s\n", x->where);
    printf("Wi-Fi adapter: %s (radio %s)\n", ad.name, ad.power[0] ? ad.power : "state unknown");
    printf("Network:       %s%s\n", st.ssid[0] ? st.ssid : "(none)",
           !st.ssid[0] ? "" : usable_ip(st.ip) ? " (connected)" : " (saved, not connected)");
    const char *how = !strcmp(st.source, "Bonjour") ? "found by its network name" : st.method;
    printf("IP address:    %s%s%s%s\n", st.ip[0] ? st.ip : "(none)",
           how[0] ? " (" : "", how, how[0] ? ")" : "");
    if (st.gw[0]) printf("Router:        %s\n", st.gw);
    if (st.host[0]) printf("Host name:     %s\n", st.host);
    if (st.ssid[0] && st.enc[0])
        printf("Security:      %s%s%s\n", st.enc, st.auth[0] && strcmp(st.auth, st.enc) ? " / " : "",
               st.auth[0] && strcmp(st.auth, st.enc) ? st.auth : "");
    if (!usable_ip(st.ip)) {
        vsa_t v[16];
        print_vsa(v, get_vsa(x, &ad, v, 16));
    }
    return 0;
}

static int by_strength(const void *a, const void *b)
{
    const net_t *x = a, *y = b;
    return atoi(y->strength) - atoi(x->strength);
}

static int cmd_scan(xport_t *x)
{
    adapter_t ad;
    if (find_wifi_adapter(x, &ad)) return 1;
    if (strcasecmp(ad.power, "on")) set_power(x, &ad, "on");
    net_t nets[64];
    int n = scan(x, &ad, nets, 64);
    if (n < 0) return 1;
    qsort(nets, (size_t)n, sizeof(net_t), by_strength);
    printf("%-32s  %-8s  %-10s  %s\n", "NETWORK", "SIGNAL", "SECURITY", "CHANNEL");
    for (int i = 0; i < n; i++)
        printf("%-32s  %-8s  %-10s  %s\n", nets[i].ssid,
               nets[i].strength[0] ? nets[i].strength : "?", nets[i].enc[0] ? nets[i].enc : "?", nets[i].channel);
    if (!n) printf("(the printer sees no networks; is it near the router?)\n");
    printf("The 2.4 GHz band only: these printers cannot see 5 GHz networks.\n");
    return 0;
}

static char *read_password(const char *ssid, int from_stdin)
{
    static char pw[256];
    if (from_stdin) {
        if (!fgets(pw, sizeof(pw), stdin)) die("no password on stdin");
        pw[strcspn(pw, "\r\n")] = 0;
        return pw;
    }
#ifdef __APPLE__
    char prompt[200];
    snprintf(prompt, sizeof(prompt), "Password for %s: ", ssid);
    if (!readpassphrase(prompt, pw, sizeof(pw), RPP_REQUIRE_TTY)) die("could not read the password");
    return pw;
#else
    (void)ssid;
    die("use --password-stdin on this system");
    return NULL;
#endif
}

/* The kind of security a network uses, whatever the firmware calls it
 * ("wpa", "WPA2", "WPA_PSK", "wpa2Psk", "WEP", "none", "open"...). */
enum { SEC_OPEN, SEC_WEP, SEC_WPA };
static int sec_kind(const char *s)
{
    if (!s[0] || !strcasecmp(s, "none") || !strcasecmp(s, "open")) return SEC_OPEN;
    if (strcasestr(s, "wep")) return SEC_WEP;
    return SEC_WPA;
}

/* The security words of the printer's saved network, if it has one. */
static int saved_security(xport_t *x, const adapter_t *ad, char *enc, char *auth, size_t size)
{
    char uri[200];
    reply_t r;
    const char *a, *b;
    int ok = 0;
    enc[0] = auth[0] = 0;
    snprintf(uri, sizeof(uri), ADAPTERS "/%s/Profiles/Active", ad->name);
    if (http_get(x, uri, &r, 30) == 200 && xml_elem(r.body, r.body + r.body_len, "WifiProfile", &a, &b)) {
        xml_text(a, b, "EncryptionType", enc, size);
        xml_text(a, b, "AuthenticationMode", auth, size);
        word_only(enc);
        word_only(auth);
        ok = enc[0] != 0;
    }
    reply_free(&r);
    return ok;
}

typedef struct { char enc[32], auth[32]; } cand_t;

static void add_cand(cand_t *c, int *n, const char *e, const char *a)
{
    char ee[32], aa[32];
    snprintf(ee, sizeof(ee), "%s", e);
    snprintf(aa, sizeof(aa), "%s", a);
    word_only(ee);
    word_only(aa);
    if (!ee[0] || !aa[0] || *n >= 4) return;
    for (int i = 0; i < *n; i++)
        if (!strcmp(c[i].enc, ee) && !strcmp(c[i].auth, aa)) return;
    snprintf(c[*n].enc, sizeof(c[*n].enc), "%s", ee);
    snprintf(c[*n].auth, sizeof(c[*n].auth), "%s", aa);
    (*n)++;
}

/* The EncryptionType/AuthenticationMode pairs to offer the printer, in
 * order: what its own scan called the network (as HP's tools send it), what
 * its saved profile uses, then the plain LEDM words.  Firmware differs in
 * which spelling it accepts (a P1102w answers 400 to some). */
static int join_candidates(const char *scanned, const char *s_enc, const char *s_auth, cand_t *c)
{
    int n = 0, kind = sec_kind(scanned);
    if (kind == SEC_OPEN) { add_cand(c, &n, "none", "open"); return n; }
    add_cand(c, &n, scanned, scanned);
    if (s_enc && s_enc[0] && sec_kind(s_enc) == kind) add_cand(c, &n, s_enc, s_auth && s_auth[0] ? s_auth : s_enc);
    if (kind == SEC_WEP) add_cand(c, &n, "wep", "wep");
    else { add_cand(c, &n, "wpa", "wpa"); add_cand(c, &n, "wpa2", "wpa2"); }
    return n;
}

static int cmd_join(xport_t *x, const char *ssid, const char *enc_opt, int pw_stdin, int wait_s)
{
    adapter_t ad;
    if (find_wifi_adapter(x, &ad)) return 1;
    if (strcasecmp(ad.power, "on")) set_power(x, &ad, "on");

    char mode[32] = "infrastructure", enc[32] = "";
    if (enc_opt) snprintf(enc, sizeof(enc), "%s", enc_opt);
    else {
        net_t nets[64];
        int n = scan(x, &ad, nets, 64), i;
        for (i = 0; i < n; i++)
            if (!strcmp(nets[i].ssid, ssid)) break;
        if (n < 0 || i == n)
            die("the printer cannot see a network called \"%s\".  Check the name with 'hpjbig-wifi scan' "
                "(2.4 GHz only), or give its security with --security wpa|wep|none.", ssid);
        snprintf(enc, sizeof(enc), "%s", nets[i].enc);
        if (nets[i].mode[0]) snprintf(mode, sizeof(mode), "%s", nets[i].mode);
    }
    word_only(enc);
    if (!enc[0]) snprintf(enc, sizeof(enc), "wpa");
    int kind = sec_kind(enc);

    char *hex_ssid = tohex(ssid), *hex_pw = NULL;
    static const char head[] =
        "<io:Profile xmlns:io=\"http://www.hp.com/schemas/imaging/con/ledm/iomgmt/2008/11/30\" "
        "xmlns:dd=\"http://www.hp.com/schemas/imaging/con/dictionaries/1.0/\" "
        "xmlns:wifi=\"http://www.hp.com/schemas/imaging/con/wifi/2009/06/26\" "
        "xmlns:xsi=\"http://www.w3.org/2001/XMLSchema-instance\" "
        "xsi:schemaLocation=\"http://www.hp.com/schemas/imaging/con/ledm/iomgmt/2008/11/30 ../../schemas/IoMgmt.xsd "
        "http://www.hp.com/schemas/imaging/con/dictionaries/1.0/ ../../schemas/dd/DataDictionaryMasterLEDM.xsd\">"
        "<io:AdapterProfile><io:WifiProfile><wifi:SSID>%s</wifi:SSID>"
        "<wifi:CommunicationMode>%s</wifi:CommunicationMode>"
        "<wifi:EncryptionType>%s</wifi:EncryptionType>"
        "<wifi:AuthenticationMode>%s</wifi:AuthenticationMode>%s"
        "</io:WifiProfile></io:AdapterProfile></io:Profile>";
    char *key = NULL;
    if (kind != SEC_OPEN) {
        char *pw = read_password(ssid, pw_stdin);
        size_t l = strlen(pw);
        if (kind == SEC_WPA && (l < 8 || l > 63))
            die("a WPA password has 8 to 63 characters");
        hex_pw = tohex(pw);
        memset(pw, 0, l);
        if (asprintf(&key, "<io:KeyInfo><io:WpaPassPhraseInfo><wifi:RsnEncryption>AESOrTKIP</wifi:RsnEncryption>"
                           "<wifi:RsnAuthorization>autoWPA</wifi:RsnAuthorization><wifi:PassPhrase>%s</wifi:PassPhrase>"
                           "</io:WpaPassPhraseInfo></io:KeyInfo>", hex_pw) < 0) die("out of memory");
    }
    cand_t cand[4];
    char s_enc[32] = "", s_auth[32] = "";
    if (kind != SEC_OPEN) saved_security(x, &ad, s_enc, s_auth, sizeof(s_enc));
    int nc = join_candidates(enc, s_enc, s_auth, cand);
    char uri[200];
    snprintf(uri, sizeof(uri), ADAPTERS "/%s/Profiles/Active", ad.name);
    int codes[4], tried = 0, code = -1;
    char reasons[4][200];
    for (int i = 0; i < nc; i++) {
        char *xml = NULL;
        if (asprintf(&xml, head, hex_ssid, mode, cand[i].enc, cand[i].auth, key ? key : "") < 0) die("out of memory");
        vlog("trying security %s/%s\n", cand[i].enc, cand[i].auth);
        reply_t r;
        http(x, "PUT", uri, xml, &r, 60);
        code = codes[i] = r.code;
        reply_reason(r.body ? r.body : "", r.body ? r.body_len : 0, reasons[i], sizeof(reasons[i]));
        reply_free(&r);
        memset(xml, 0, strlen(xml));
        free(xml);
        tried = i + 1;
        /* Only a "bad request" is worth another spelling. */
        if (code == 200 || code == 204 || code < 400 || code >= 500) break;
    }
    if (key) { memset(key, 0, strlen(key)); free(key); }
    if (hex_pw) { memset(hex_pw, 0, strlen(hex_pw)); free(hex_pw); }
    free(hex_ssid);
    if (code != 200 && code != 204) {
        fprintf(stderr, "hpjbig-wifi: the printer refused the network settings for \"%s\":\n", ssid);
        for (int i = 0; i < tried; i++)
            fprintf(stderr, "  security %s: HTTP %d%s%s%s\n", cand[i].enc, codes[i],
                    reasons[i][0] ? " (" : "", reasons[i], reasons[i][0] ? ")" : "");
        fprintf(stderr, "Check the password.  'hpjbig-wifi -vv join NETWORK' shows the "
                        "printer's full replies (never the password).\n");
        return 1;
    }
    printf("The printer accepted the settings for \"%s\" (security %s) and is joining it.\n", ssid, cand[tried - 1].enc);
    if (wait_s <= 0) {
        printf("Run 'hpjbig-wifi status' in a minute to see its address.\n");
        return 0;
    }
    printf("Waiting up to %d seconds for it to connect (it can take 2 minutes)...\n", wait_s);
    fflush(stdout);
    status_t st;
    vsa_t v[16], before[16];
    int nbefore = 0;
    /* Time is wall-clock: each round's requests (and a Bonjour lookup that
     * finds nothing) take seconds of their own. */
    time_t t0 = time(NULL);
    int said = 0;
    for (int t = 0; t < wait_s; t = (int)(time(NULL) - t0)) {
        sleep(5);
        t = (int)(time(NULL) - t0);
        get_status(x, &ad, &st);
        if (usable_ip(st.ip) && !strcmp(st.ssid, ssid)) {
            printf("Joined.  IP address: %s\n", st.ip);
            printf("Add it in System Settings > Printers & Scanners > Add Printer > IP, address %s,\n"
                   "protocol \"HP Jetdirect - Socket\", then choose your model's \"..., hpjbig\" driver\n"
                   "(for a P1102w: \"HP LaserJet Professional P1102w, hpjbig\").\n", st.ip);
            return 0;
        }
        /* Stop early when the printer says twice in a row that it can't
         * connect with these settings (a wrong password, for one). */
        int n = t >= 15 ? get_vsa(x, &ad, v, 16) : 0, nb = 0;
        for (int i = 0; i < n; i++) if (vsa_blocks(&v[i])) v[nb++] = v[i];
        if (nb && nb == nbefore && !memcmp(v, before, nb * sizeof(v[0]))) {
            printf("The printer could not connect to \"%s\":\n", ssid);
            print_vsa(v, nb);
            return 2;
        }
        memcpy(before, v, nb * sizeof(v[0]));
        nbefore = nb;
        if (t / 30 > said) { said = t / 30; printf("  still waiting (%d s)...\n", t); fflush(stdout); }
    }
    printf("The printer has not connected to \"%s\" after %d seconds.\n", ssid, wait_s);
    print_vsa(v, get_vsa(x, &ad, v, 16));
    printf("Check the password and run 'hpjbig-wifi status' again in a minute.\n");
    return 2;
}

static void usage(void)
{
    fprintf(stderr,
        "usage: hpjbig-wifi [options] list | status | scan | join NETWORK\n"
        "  list            HP printers on USB and their interfaces (--all: every USB device)\n"
        "  status          the printer's Wi-Fi network and address\n"
        "  scan            networks the printer can see\n"
        "  join NETWORK    join a network; asks for its password\n"
        "options:\n"
        "  --host ADDR[:PORT]   use the printer's web server on the network instead of USB\n"
        "  --pid 0xNNNN         pick the USB product id (default: any HP printer)\n"
        "  --security wpa|wep|none   skip the scan that finds this\n"
        "  --password-stdin     read the password from standard input\n"
        "  --wait SECONDS       after join, wait for an address (default 120)\n"
        "  -v                   show the HTTP requests (never the password)\n");
    exit(2);
}

int main(int argc, char **argv)
{
    const char *host = NULL, *sec = NULL, *cmd = NULL, *ssid = NULL;
    int pid = -1, pw_stdin = 0, wait_s = 120, all = 0;
    for (int i = 1; i < argc; i++) {
        const char *a = argv[i];
        if (!strcmp(a, "--host") && i + 1 < argc) host = argv[++i];
        else if (!strcmp(a, "--pid") && i + 1 < argc) pid = (int)strtol(argv[++i], NULL, 0);
        else if (!strcmp(a, "--security") && i + 1 < argc) sec = argv[++i];
        else if (!strcmp(a, "--password-stdin")) pw_stdin = 1;
        else if (!strcmp(a, "--wait") && i + 1 < argc) wait_s = atoi(argv[++i]);
        else if (!strcmp(a, "--all")) all = 1;
        else if (!strcmp(a, "-v")) Verbose++;
        else if (!strcmp(a, "-vv")) Verbose += 2;
        else if (!strcmp(a, "-h") || !strcmp(a, "--help")) usage();
        else if (a[0] == '-') usage();
        else if (!cmd) cmd = a;
        else if (!ssid) ssid = a;
        else usage();
    }
    if (!cmd) usage();
    if (sec && strcasecmp(sec, "wpa") && strcasecmp(sec, "wep") && strcasecmp(sec, "none")) usage();
    if (!strcmp(cmd, "list")) return cmd_list(pid, all);

    xport_t x;
    memset(&x, 0, sizeof(x));
    if (host) open_tcp(&x, host); else open_usb(&x, pid);
    int rc;
    if (!strcmp(cmd, "status")) rc = cmd_status(&x);
    else if (!strcmp(cmd, "scan")) rc = cmd_scan(&x);
    else if (!strcmp(cmd, "join") && ssid) rc = cmd_join(&x, ssid, sec, pw_stdin, wait_s);
    else usage(), rc = 2;
    x.close(&x);
    return rc;
}
