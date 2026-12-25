/* SPDX-License-Identifier: GPL-2.0-or-later */
/*
 * The LEDM requests of hpjbig-wifi: HP's settings interface, HTTP with XML
 * bodies.  The requests and XML follow HPLIP's base/LedmWifi.py
 * (copyright HP Development Company, L.P.; GPL-2.0-or-later).
 */
#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>

#include "wifi.h"

#define ADAPTERS "/IoMgmt/Adapters"

int find_wifi_adapter(xport_t *x, adapter_t *ad)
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

void set_power(xport_t *x, const adapter_t *ad, const char *state)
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

int scan(xport_t *x, const adapter_t *ad, net_t *nets, int max)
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
void get_status(xport_t *x, const adapter_t *ad, status_t *st)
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

int get_vsa(xport_t *x, const adapter_t *ad, vsa_t *v, int max)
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

/* The security words of the printer's saved network, if it has one. */
int saved_security(xport_t *x, const adapter_t *ad, char *enc, char *auth, size_t size)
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

/* The Profiles/Active body for joining a network; hex_pw is NULL for an
 * open network.  The caller frees it. */
char *ledm_profile_xml(const char *hex_ssid, const char *mode, const char *enc,
                       const char *auth, const char *hex_pw)
{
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
    char *key = NULL, *xml = NULL;
    if (hex_pw &&
        asprintf(&key, "<io:KeyInfo><io:WpaPassPhraseInfo><wifi:RsnEncryption>AESOrTKIP</wifi:RsnEncryption>"
                       "<wifi:RsnAuthorization>autoWPA</wifi:RsnAuthorization><wifi:PassPhrase>%s</wifi:PassPhrase>"
                       "</io:WpaPassPhraseInfo></io:KeyInfo>", hex_pw) < 0) die("out of memory");
    if (asprintf(&xml, head, hex_ssid, mode, enc, auth, key ? key : "") < 0) die("out of memory");
    if (key) { memset(key, 0, strlen(key)); free(key); }
    return xml;
}

void ledm_put_profile(xport_t *x, const adapter_t *ad, const char *xml, reply_t *r)
{
    char uri[200];
    snprintf(uri, sizeof(uri), ADAPTERS "/%s/Profiles/Active", ad->name);
    http(x, "PUT", uri, xml, r, 60);
}
