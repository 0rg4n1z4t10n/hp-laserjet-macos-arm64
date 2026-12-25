/* SPDX-License-Identifier: Apache-2.0 */
/* What hpjbig-wifi.c and ledm.c share: transports, HTTP replies, the little
 * XML reading, and the LEDM requests. */

#ifndef HPJBIG_WIFI_H
#define HPJBIG_WIFI_H

#include <stddef.h>

typedef struct { char *p; size_t len, cap; } buf_t;

typedef struct xport {
    /* Send a whole request, then read the reply into *resp. */
    int (*exchange)(struct xport *, const char *req, size_t len, buf_t *resp, int timeout_s);
    void (*close)(struct xport *);
    void *ctx;
    char where[128];
} xport_t;

typedef struct { int code; buf_t raw; const char *body; size_t body_len; buf_t dechunked; } reply_t;
typedef struct { char name[64], type[64], power[16]; } adapter_t;
typedef struct { char ssid[100], mode[32], enc[32], dbm[16], strength[8], channel[8]; } net_t;
typedef struct { char ssid[100], ip[64], mask[64], gw[64], method[32], host[100], enc[32], auth[32], source[32]; } status_t;
typedef struct { char rule[8], sev[16]; } vsa_t;

extern int Verbose;

void die(const char *fmt, ...);
void vlog(const char *fmt, ...);
void reply_free(reply_t *r);
int http(xport_t *x, const char *method, const char *uri, const char *xml, reply_t *out, int timeout_s);
int http_get(xport_t *x, const char *uri, reply_t *out, int timeout_s);
const char *xml_elem(const char *s, const char *end, const char *local,
                     const char **in, const char **in_end);
int xml_text(const char *s, const char *end, const char *local, char *out, size_t n);
void unhex(const char *in, char *out, size_t n);
void word_only(char *s);
int usable_ip(const char *ip);
int nonzero(const char *v);
int nonempty(const char *v);
int first_leaf(const char *s, const char *end, const char *const *names,
               int (*ok)(const char *), char *out, size_t n);
int lookup_ipv4(const char *name, char *out, size_t n);

/* ledm.c */
int find_wifi_adapter(xport_t *x, adapter_t *ad);
void set_power(xport_t *x, const adapter_t *ad, const char *state);
int scan(xport_t *x, const adapter_t *ad, net_t *nets, int max);
void get_status(xport_t *x, const adapter_t *ad, status_t *st);
int get_vsa(xport_t *x, const adapter_t *ad, vsa_t *v, int max);
int saved_security(xport_t *x, const adapter_t *ad, char *enc, char *auth, size_t size);
char *ledm_profile_xml(const char *hex_ssid, const char *mode, const char *enc,
                       const char *auth, const char *hex_pw);
void ledm_put_profile(xport_t *x, const adapter_t *ad, const char *xml, reply_t *r);

#endif
