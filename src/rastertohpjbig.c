/*
 * rastertohpjbig - native CUPS raster filter for HP host-based JBIG LaserJets
 *
 * Supports three printer languages:
 *
 *   ZjStream ("zjs")  HP LaserJet Pro P1100 series (P1102 ... P1109, w),
 *                     P1560, P1600 series (foo2zjs "-z2" family)
 *   ZjStream ("zjs1") HP LaserJet 1022, M1319f, P2035 (foo2zjs "-z1")
 *   XQX      ("xqx")  HP LaserJet P1005 ... P1009, P1505, M1005, M1120,
 *                     P2014, Pro M1130 and M1210 series (foo2xqx family)
 *
 * It reads CUPS raster (as produced by macOS's built-in cgpdftoraster),
 * halftones it to 1 bit, compresses each page with JBIG (JBIG-KIT) and wraps
 * it in the printer's stream format.  No Ghostscript is needed.
 *
 * The stream layout follows foo2zjs.c and foo2xqx.c by Rick Richardson,
 * which are the reference implementations for these protocols.
 *
 * Copyright (C) 2026 hp-laserjet-macos-arm64 contributors
 * Portions derived from foo2zjs/foo2xqx, Copyright (C) Rick Richardson.
 *
 * This program is free software; you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation; either version 2 of the License, or
 * (at your option) any later version.
 *
 * This program is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
 * GNU General Public License for more details.
 */

#include <cups/cups.h>
#include <cups/ppd.h>
#include <cups/raster.h>
#include <cups/sidechannel.h>

#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <signal.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#include "jbig.h"
#include "hp-halftone.h"

#ifndef HPJBIG_VERSION
#define HPJBIG_VERSION "dev"
#endif

#ifndef HPJBIG_FIRMWARE_DIR
#define HPJBIG_FIRMWARE_DIR "/Library/Printers/hpjbig/firmware"
#endif

/* ------------------------------------------------------------------------ */
/* Protocol constants (see third_party/foo2zjs-tools/zjs.h and xqx.h)       */
/* ------------------------------------------------------------------------ */

enum { PROTO_ZJS = 1, PROTO_XQX = 2, PROTO_ZJS1 = 3 };
#define IS_ZJS(p) ((p) == PROTO_ZJS || (p) == PROTO_ZJS1)

/* ZjStream chunk types */
enum {
    ZJT_START_DOC = 0, ZJT_END_DOC = 1, ZJT_START_PAGE = 2, ZJT_END_PAGE = 3,
    ZJT_JBIG_BIH = 4, ZJT_JBIG_BID = 5, ZJT_END_JBIG = 6
};

/* ZjStream item tags */
enum {
    ZJI_PAGECOUNT = 0, ZJI_DMCOLLATE = 1, ZJI_DMDUPLEX = 2, ZJI_DMPAPER = 3,
    ZJI_DMCOPIES = 4, ZJI_DMDEFAULTSOURCE = 5, ZJI_DMMEDIATYPE = 6,
    ZJI_NBIE = 7, ZJI_RESOLUTION_X = 8, ZJI_RESOLUTION_Y = 9,
    ZJI_RASTER_X = 12, ZJI_RASTER_Y = 13, ZJI_VIDEO_BPP = 16,
    ZJI_VIDEO_X = 17, ZJI_VIDEO_Y = 18, ZJI_RET = 22, ZJI_ECONOMODE = 23
};
#define ZJIT_UINT32 1

/* XQX chunk types */
enum {
    XQX_START_DOC = 1, XQX_END_DOC = 2, XQX_START_PAGE = 3, XQX_END_PAGE = 4,
    XQX_START_PLANE = 5, XQX_END_PLANE = 6, XQX_JBIG = 7
};

/* XQX item tags */
#define XQXI_DMDUPLEX        0x10000002u
#define XQXI_COPIES          0x20000005u
#define XQXI_DMDEFAULTSOURCE 0x20000006u
#define XQXI_DMMEDIATYPE     0x20000000u
#define XQXI_RESOLUTION_X    0x20000008u
#define XQXI_RESOLUTION_Y    0x20000009u
#define XQXI_RASTER_X        0x2000000du
#define XQXI_RASTER_Y        0x2000000eu
#define XQXI_VIDEO_BPP       0x2000000au
#define XQXI_VIDEO_X         0x2000000fu
#define XQXI_VIDEO_Y         0x20000010u
#define XQXI_ECONOMODE       0x20000011u
#define XQXI_DMPAPER         0x20000001u
#define XQXI_BIH             0x40000002u
#define XQXI_END             0x80000001u

/* Output device resolution.  "1200x600" is sent as 600 dpi, 2 bits/pixel. */
#define OUT_XRES 1200
#define OUT_YRES 600

/* ------------------------------------------------------------------------ */
/* Settings                                                                 */
/* ------------------------------------------------------------------------ */

typedef struct {
    int  protocol;      /* PROTO_ZJS (-z2), PROTO_ZJS1 (-z1) or PROTO_XQX */
    int  density;       /* 1..5 */
    int  economode;     /* 0/1 */
    int  media;         /* DMMEDIA code */
    int  source;        /* DMBIN code */
    int  firmware;      /* 0=never, 1=auto */
    char firmware_name[64];
    int  dither;        /* DITHER_HP, DITHER_DIFFUSION or DITHER_THRESHOLD */
    char halftone_name[16];   /* the PPD's *hpjbigHalftone */
} settings_t;

enum { DITHER_HP, DITHER_DIFFUSION, DITHER_THRESHOLD };

static settings_t S = {
    PROTO_ZJS, 3, 0, 1, 7, 1, "", DITHER_HP, ""
};

static int Verbose = 0;
static volatile sig_atomic_t Canceled = 0;

static void
msg(const char *level, const char *fmt, ...)
{
    va_list ap;
    fprintf(stderr, "%s: ", level);
    va_start(ap, fmt);
    vfprintf(stderr, fmt, ap);
    va_end(ap);
    fputc('\n', stderr);
}

static void
die(const char *fmt, ...)
{
    va_list ap;
    fputs("ERROR: ", stderr);
    va_start(ap, fmt);
    vfprintf(stderr, fmt, ap);
    va_end(ap);
    fputc('\n', stderr);
    exit(1);
}

static void
on_cancel(int sig)
{
    (void)sig;
    Canceled = 1;
}

/* ------------------------------------------------------------------------ */
/* Big-endian output helpers                                                */
/* ------------------------------------------------------------------------ */

static FILE *Out;

static void
put_bytes(const void *p, size_t n)
{
    if (n && fwrite(p, 1, n, Out) != n)
        die("Unable to write print data: %s", strerror(errno));
}

static void
put_be32(uint32_t v)
{
    unsigned char b[4] = { v >> 24, v >> 16, v >> 8, v };
    put_bytes(b, 4);
}

static void
put_be16(uint16_t v)
{
    unsigned char b[2] = { v >> 8, v };
    put_bytes(b, 2);
}

/* ZjStream: 16-byte chunk header */
static void
zjs_chunk(uint32_t type, uint16_t rsvd, uint32_t items, uint32_t size)
{
    put_be32(16 + size);
    put_be32(type);
    put_be32(items);
    put_be16(rsvd);
    put_bytes("ZZ", 2);
}

static void
zjs_item(uint16_t item, uint32_t value)
{
    put_be32(12);
    put_be16(item);
    unsigned char t[2] = { ZJIT_UINT32, 0 };
    put_bytes(t, 2);
    put_be32(value);
}

/* XQX: 8-byte chunk header, 12-byte items */
static void
xqx_chunk(uint32_t type, uint32_t items)
{
    put_be32(type);
    put_be32(items);
}

static void
xqx_item(uint32_t item, uint32_t value)
{
    put_be32(item);
    put_be32(4);
    put_be32(value);
}

static void
xqx_item_bytes(uint32_t item, const unsigned char *buf, uint32_t len)
{
    put_be32(item);
    put_be32(len);
    put_bytes(buf, len);
}

/* ------------------------------------------------------------------------ */
/* JBIG output chain: first element is the 20-byte BIH, the rest are        */
/* 64 KiB pieces (the printers misbehave with larger pieces).               */
/* ------------------------------------------------------------------------ */

typedef struct chunk_s {
    unsigned char  *data;
    size_t          len;
    size_t          cap;
    struct chunk_s *next;
} chunk_t;

typedef struct {
    chunk_t *head;
    chunk_t *tail;
} chain_t;

static chunk_t *
chunk_new(size_t cap)
{
    chunk_t *c = calloc(1, sizeof(*c));
    if (!c || !(c->data = malloc(cap)))
        die("Out of memory");
    c->cap = cap;
    return c;
}

static void
jbig_out(unsigned char *start, size_t len, void *arg)
{
    chain_t *ch = arg;

    if (!ch->head) {
        if (len != 20)
            die("Internal error: first JBIG chunk is %zu bytes, not a BIH", len);
        ch->head = ch->tail = chunk_new(20);
        memcpy(ch->head->data, start, 20);
        ch->head->len = 20;
        return;
    }
    while (len > 0) {
        if (ch->tail == ch->head || ch->tail->len == ch->tail->cap) {
            chunk_t *c = chunk_new(65536);
            ch->tail->next = c;
            ch->tail = c;
        }
        size_t room = ch->tail->cap - ch->tail->len;
        size_t n = len < room ? len : room;
        memcpy(ch->tail->data + ch->tail->len, start, n);
        ch->tail->len += n;
        start += n;
        len -= n;
    }
}

static void
chain_free(chain_t *ch)
{
    chunk_t *c = ch->head;
    while (c) {
        chunk_t *n = c->next;
        free(c->data);
        free(c);
        c = n;
    }
    ch->head = ch->tail = NULL;
}

/* ------------------------------------------------------------------------ */
/* Paper sizes: codes and unprintable margins (in 1200x600 output pixels),  */
/* taken from foo2zjs-wrapper (-z2) and foo2xqx-wrapper.                     */
/* ------------------------------------------------------------------------ */

typedef struct {
    const char *name;      /* PPD PageSize name */
    double w_pt, h_pt;     /* size in points */
    int code;              /* DMPAPER code */
    int zjs[4];            /* ulx uly lrx lry */
    int xqx[4];
} paper_t;

static const paper_t Papers[] = {
    { "Letter",     612,  792,   1, {192, 96, 192, 96}, {177, 84, 177, 84} },
    { "Legal",      612, 1008,   5, {192, 96, 192, 96}, {177, 96, 177, 96} },
    { "Executive",  522,  756,   7, {192, 96, 192, 96}, {192, 96, 192, 96} },
    { "A4",         595,  842,   9, {192, 96, 192, 96}, {176, 84, 176, 84} },
    { "A5",         420,  595,  11, {192, 96, 192, 96}, {192, 96, 192, 96} },
    { "B5",         516,  729,  13, {192, 96, 192, 96}, {192, 96, 192, 96} },
    { "Env10",      297,  684,  20, {192, 96, 192, 96}, {171, 78, 171, 78} },
    { "EnvDL",      312,  624,  27, {192, 96, 192, 96}, {176, 84, 176, 84} },
    { "EnvC5",      459,  649,  28, {192, 96, 192, 96}, {170, 80, 169, 80} },
    { "EnvISOB5",   499,  709,  34, {192, 96, 192, 96}, {174, 74, 174, 74} },
    { "EnvMonarch", 279,  540,  37, {192, 96, 192, 96}, {174, 78, 173, 78} },
};
#define NPAPERS (sizeof(Papers) / sizeof(Papers[0]))

static const paper_t *
find_paper(const char *name, double w_pt, double h_pt)
{
    size_t i;
    const paper_t *best = NULL;
    double bestd = 1e9;

    if (name && *name) {
        for (i = 0; i < NPAPERS; i++)
            if (!strcasecmp(name, Papers[i].name))
                return &Papers[i];
    }
    for (i = 0; i < NPAPERS; i++) {
        double d = fabs(Papers[i].w_pt - w_pt) + fabs(Papers[i].h_pt - h_pt);
        if (d < bestd) {
            bestd = d;
            best = &Papers[i];
        }
    }
    if (bestd > 6)
        msg("WARNING", "Page size %.0fx%.0f pt is not a standard size; "
            "using %s settings", w_pt, h_pt, best->name);
    return best;
}

/* ------------------------------------------------------------------------ */
/* Option handling                                                          */
/* ------------------------------------------------------------------------ */

static const char *
opt_value(ppd_file_t *ppd, int num_options, cups_option_t *options,
          const char *name)
{
    const char *v = cupsGetOption(name, num_options, options);
    if (v)
        return v;
    if (ppd) {
        ppd_choice_t *c = ppdFindMarkedChoice(ppd, name);
        if (c)
            return c->choice;
    }
    return NULL;
}

static int
is_true(const char *v)
{
    return v && (!strcasecmp(v, "true") || !strcasecmp(v, "on") ||
                 !strcasecmp(v, "yes") || !strcmp(v, "1"));
}

static void
load_settings(ppd_file_t *ppd, int num_options, cups_option_t *options)
{
    const char *v;

    if (ppd) {
        ppd_attr_t *a = ppdFindAttr(ppd, "hpjbigProtocol", NULL);
        if (a && a->value) {
            if (!strcasecmp(a->value, "xqx"))
                S.protocol = PROTO_XQX;
            else if (!strcasecmp(a->value, "zjs"))
                S.protocol = PROTO_ZJS;
            else if (!strcasecmp(a->value, "zjs1"))
                S.protocol = PROTO_ZJS1;
        }
        a = ppdFindAttr(ppd, "hpjbigFirmware", NULL);
        if (a && a->value)
            snprintf(S.firmware_name, sizeof(S.firmware_name), "%s", a->value);
        a = ppdFindAttr(ppd, "hpjbigHalftone", NULL);
        if (a && a->value)
            snprintf(S.halftone_name, sizeof(S.halftone_name), "%s", a->value);
    }
    if ((v = cupsGetOption("hpjbig-halftone", num_options, options)))
        snprintf(S.halftone_name, sizeof(S.halftone_name), "%s", v);
    if ((v = cupsGetOption("hpjbig-protocol", num_options, options))) {
        S.protocol = !strcasecmp(v, "xqx")  ? PROTO_XQX :
                     !strcasecmp(v, "zjs1") ? PROTO_ZJS1 : PROTO_ZJS;
    }

    if ((v = opt_value(ppd, num_options, options, "HPDensity"))) {
        int d = atoi(v);
        if (d >= 1 && d <= 5)
            S.density = d;
    }
    S.economode = is_true(opt_value(ppd, num_options, options, "HPEconoMode"));

    if ((v = opt_value(ppd, num_options, options, "MediaType"))) {
        static const struct { const char *n; int c; } m[] = {
            { "Plain", 1 }, { "Standard", 1 }, { "Transparency", 2 },
            { "Light", 258 }, { "Cardstock", 261 }, { "Heavy", 262 },
            { "Rough", 263 }, { "Labels", 265 }, { "Envelope", 267 },
            { "Vellum", 273 }, { "Color", 512 }, { "Letterhead", 513 },
            { "Preprinted", 514 }, { "Prepunched", 515 }, { "Recycled", 516 },
        };
        size_t i;
        for (i = 0; i < sizeof(m) / sizeof(m[0]); i++)
            if (!strcasecmp(v, m[i].n))
                S.media = m[i].c;
    }

    if ((v = opt_value(ppd, num_options, options, "InputSlot"))) {
        if (!strcasecmp(v, "Manual") || !strcasecmp(v, "ManualFeed"))
            S.source = 4;
        else if (!strcasecmp(v, "Tray1") || !strcasecmp(v, "Upper"))
            S.source = 1;
        else
            S.source = 7;
    }

    if ((v = opt_value(ppd, num_options, options, "HPFirmwareDownload")))
        S.firmware = strcasecmp(v, "Never") != 0;

    if ((v = opt_value(ppd, num_options, options, "HPHalftone")))
        S.dither = !strcasecmp(v, "Threshold") ? DITHER_THRESHOLD :
                   !strcasecmp(v, "Diffusion") ? DITHER_DIFFUSION : DITHER_HP;
}

/* ------------------------------------------------------------------------ */
/* Firmware (XQX printers such as the P1005 forget their firmware at        */
/* power-off and need it sent from the host).                               */
/* ------------------------------------------------------------------------ */

static void
maybe_send_firmware(void)
{
    char devid[2048];
    int len = sizeof(devid) - 1;
    cups_sc_status_t st;
    char path[1024];

    if (!S.firmware || !S.firmware_name[0])
        return;

    if (getenv("HPJBIG_ASSUME_FIRMWARE")) /* for tests */
        return;

    st = cupsSideChannelDoRequest(CUPS_SC_CMD_GET_DEVICE_ID, devid, &len, 5.0);
    if (st != CUPS_SC_STATUS_OK || len <= 0) {
        msg("DEBUG", "Device ID not available (status %d); not sending firmware",
            (int)st);
        return;
    }
    devid[len] = '\0';
    msg("DEBUG", "Printer device ID: %s", devid);
    if (strstr(devid, "FWVER")) {
        msg("DEBUG", "Printer firmware already loaded");
        return;
    }

    snprintf(path, sizeof(path), "%s/%s", HPJBIG_FIRMWARE_DIR, S.firmware_name);
    FILE *fp = fopen(path, "rb");
    if (!fp) {
        msg("ERROR", "The printer needs its firmware, but %s is missing. "
            "Run 'sudo /Library/Printers/hpjbig/bin/hpjbig-get-firmware'.",
            path);
        return;
    }
    msg("INFO", "Sending printer firmware %s", S.firmware_name);
    fputs("STATE: +hpjbig-firmware-loading\n", stderr);
    char buf[65536];
    size_t n;
    while ((n = fread(buf, 1, sizeof(buf), fp)) > 0)
        put_bytes(buf, n);
    fclose(fp);
    fflush(Out);
    /* Give the printer time to boot the new firmware. */
    sleep(10);
    fputs("STATE: -hpjbig-firmware-loading\n", stderr);
}

/* ------------------------------------------------------------------------ */
/* Document framing                                                         */
/* ------------------------------------------------------------------------ */

static void
pjl_header(void)
{
    char datetime[15];
    time_t now = time(NULL);
    const char *fixed = getenv("HPJBIG_FIXED_DATETIME"); /* for tests */

    if (fixed)
        snprintf(datetime, sizeof(datetime), "%s", fixed);
    else
        strftime(datetime, sizeof(datetime), "%Y%m%d%H%M%S", localtime(&now));

    fprintf(Out, "\033%%-12345X@PJL JOB\n");
    fprintf(Out, "@PJL SET JAMRECOVERY=OFF\n");
    fprintf(Out, "@PJL SET DENSITY=%d\n", S.density);
    fprintf(Out, "@PJL SET ECONOMODE=%s\n", S.economode ? "ON" : "OFF");
    fprintf(Out, "@PJL SET RET=MEDIUM\n");
    fprintf(Out, "@PJL INFO STATUS\n");
    fprintf(Out, "@PJL USTATUS DEVICE = ON\n");
    fprintf(Out, "@PJL USTATUS JOB = ON\n");
    fprintf(Out, "@PJL USTATUS PAGE = ON\n");
    fprintf(Out, "@PJL USTATUS TIMED = 30\n");
    fprintf(Out, "@PJL SET JOBATTR=\"JobAttr4=%s\"", datetime);
    fputc(0, Out);
    fprintf(Out, "\033%%-12345X");
}

static void
start_doc(void)
{
    pjl_header();
    if (S.protocol == PROTO_ZJS) {
        put_bytes("JZJZ", 4);
        /* items: DMCOLLATE, DMDUPLEX */
        zjs_chunk(ZJT_START_DOC, 2 * 12, 2, 2 * 12);
        zjs_item(ZJI_DMCOLLATE, 0);
        zjs_item(ZJI_DMDUPLEX, 1);
    } else if (S.protocol == PROTO_ZJS1) {
        put_bytes("JZJZ", 4);
        /* foo2zjs -z1: fixed reserved field 0x24; DMCOLLATE, DMDUPLEX, PAGECOUNT */
        zjs_chunk(ZJT_START_DOC, 0x24, 3, 3 * 12);
        zjs_item(ZJI_DMCOLLATE, 0);
        zjs_item(ZJI_DMDUPLEX, 1);
        zjs_item(ZJI_PAGECOUNT, 0);
    } else {
        put_bytes(",XQX", 4);
        xqx_chunk(XQX_START_DOC, 7);
        xqx_item(0x80000000u, 84);
        xqx_item(0x10000005u, 1);
        xqx_item(0x10000001u, 0);
        xqx_item(XQXI_DMDUPLEX, 0);
        xqx_item(0x10000000u, 0);
        xqx_item(0x10000003u, 1);
        xqx_item(XQXI_END, 0xdeadbeef);
    }
}

static void
end_doc(void)
{
    if (IS_ZJS(S.protocol))
        zjs_chunk(ZJT_END_DOC, 0, 0, 0);
    else
        xqx_chunk(XQX_END_DOC, 0);
    fprintf(Out, "\033%%-12345X@PJL EOJ\n");
    fprintf(Out, "\033%%-12345X");
}

/* ------------------------------------------------------------------------ */
/* One page                                                                 */
/* ------------------------------------------------------------------------ */

typedef struct {
    int paper_code;
    int real_w;         /* image width in 1200-dpi pixels (unpadded) */
    int jbig_w;         /* width rounded up to 128 */
    int h;
} page_geom_t;

static void
write_page_zjs(const page_geom_t *g, chain_t *ch)
{
    const int bpp = OUT_XRES / 600;
    const int z1 = S.protocol == PROTO_ZJS1;
    int nitems;
    chunk_t *c;

    if (z1) {
        /* foo2zjs -z1: always 13 items, reserved field 0x9c, ECONOMODE
           always present, no RET */
        nitems = 13;
        zjs_chunk(ZJT_START_PAGE, 0x9c, nitems, nitems * 12);
        zjs_item(ZJI_ECONOMODE, S.economode);
    } else {
        /* foo2zjs -z2 */
        nitems = 13 + (S.economode ? 1 : 0);
        zjs_chunk(ZJT_START_PAGE, nitems * 12, nitems, nitems * 12);
        if (S.economode)
            zjs_item(ZJI_ECONOMODE, 1);
    }
    zjs_item(ZJI_VIDEO_X, g->real_w / bpp);
    zjs_item(ZJI_VIDEO_Y, g->h);
    zjs_item(ZJI_VIDEO_BPP, bpp);
    zjs_item(ZJI_RASTER_X, g->real_w);
    zjs_item(ZJI_RASTER_Y, g->h);
    zjs_item(ZJI_NBIE, 1);
    zjs_item(ZJI_RESOLUTION_X, 600);
    zjs_item(ZJI_RESOLUTION_Y, OUT_YRES);
    if (!z1)
        zjs_item(ZJI_RET, 1);
    zjs_item(ZJI_DMDEFAULTSOURCE, S.source);
    zjs_item(ZJI_DMCOPIES, 1);
    zjs_item(ZJI_DMPAPER, g->paper_code);
    zjs_item(ZJI_DMMEDIATYPE, S.media);

    /* BIH */
    zjs_chunk(ZJT_JBIG_BIH, 0, 0, 20);
    put_bytes(ch->head->data, 20);

    /* BIDs; the last one is padded to 4 bytes plus 16 extra zero bytes */
    for (c = ch->head->next; c && c->len; c = c->next) {
        size_t pad = 0;
        if (!c->next || !c->next->len)
            pad = 16 + 4 * ((c->len + 3) / 4) - c->len;
        zjs_chunk(ZJT_JBIG_BID, 0, 0, c->len + pad);
        put_bytes(c->data, c->len);
        static const unsigned char zeros[32];
        put_bytes(zeros, pad);
    }
    zjs_chunk(ZJT_END_JBIG, 0, 0, 0);
    zjs_chunk(ZJT_END_PAGE, 0, 0, 0);
}

static void
write_page_xqx(const page_geom_t *g, chain_t *ch)
{
    const int bpp = OUT_XRES / 600;
    chunk_t *c;
    int first = 1;

    xqx_chunk(XQX_START_PAGE, 15);
    xqx_item(0x80000000u, 180);
    xqx_item(XQXI_COPIES, 1);
    xqx_item(XQXI_DMDEFAULTSOURCE, S.source);
    xqx_item(XQXI_DMMEDIATYPE, S.media);
    xqx_item(0x20000007u, 1);
    xqx_item(XQXI_RESOLUTION_X, 600);
    xqx_item(XQXI_RESOLUTION_Y, OUT_YRES);
    xqx_item(XQXI_RASTER_X, g->jbig_w);
    xqx_item(XQXI_RASTER_Y, g->h);
    xqx_item(XQXI_VIDEO_BPP, bpp);
    xqx_item(XQXI_VIDEO_X, g->real_w / bpp);
    xqx_item(XQXI_VIDEO_Y, g->h);
    xqx_item(XQXI_ECONOMODE, S.economode);
    xqx_item(XQXI_DMPAPER, g->paper_code);
    xqx_item(XQXI_END, 0xdeadbeef);

    for (c = ch->head->next; c && c->len; c = c->next) {
        xqx_chunk(XQX_START_PLANE, 4);
        xqx_item(0x80000000u, first ? 64 : 48);
        xqx_item(0x40000000u, 0);
        if (first)
            xqx_item_bytes(XQXI_BIH, ch->head->data, 20);
        else
            xqx_item(0x40000003u, 1);
        xqx_item(XQXI_END, 0xdeadbeef);
        xqx_chunk(XQX_JBIG, (uint32_t)c->len);
        put_bytes(c->data, c->len);
        xqx_chunk(XQX_END_PLANE, 0);
        first = 0;
    }
    xqx_chunk(XQX_END_PAGE, 0);
}

static void
encode_and_write_page(const page_geom_t *g, unsigned char *bitmap)
{
    struct jbg_enc_state se;
    unsigned char *planes[1] = { bitmap };
    chain_t ch = { NULL, NULL };

    jbg_enc_init(&se, g->jbig_w, g->h, 1, planes, jbig_out, &ch);
    jbg_enc_options(&se, JBG_ILEAVE | JBG_SMID,
                    JBG_DELAY_AT | JBG_LRLTWO | JBG_TPDON | JBG_TPBON | JBG_DPON,
                    128, 0, 0);
    jbg_enc_out(&se);
    jbg_enc_free(&se);

    if (!ch.head || !ch.head->next)
        die("Internal error: JBIG encoder produced no data");

    if (IS_ZJS(S.protocol))
        write_page_zjs(g, &ch);
    else
        write_page_xqx(g, &ch);
    chain_free(&ch);
}

/* ------------------------------------------------------------------------ */
/* Raster input -> "ink" (0 = white .. 255 = full black) at input res       */
/* ------------------------------------------------------------------------ */

static void
row_to_ink(const cups_page_header2_t *h, const unsigned char *in,
           unsigned char *ink)
{
    unsigned x, w = h->cupsWidth;
    int cs = h->cupsColorSpace;
    int additive = (cs == CUPS_CSPACE_W || cs == CUPS_CSPACE_SW ||
                    cs == CUPS_CSPACE_RGB || cs == CUPS_CSPACE_SRGB ||
                    cs == CUPS_CSPACE_ADOBERGB || cs == CUPS_CSPACE_RGBW);

    if (h->cupsBitsPerPixel == 1) {
        /* 1 bit: for W, 1 = white; for K, 1 = black */
        for (x = 0; x < w; x++) {
            int bit = (in[x >> 3] >> (7 - (x & 7))) & 1;
            ink[x] = (additive ? !bit : bit) ? 255 : 0;
        }
    } else if (h->cupsBitsPerPixel == 8) {
        for (x = 0; x < w; x++)
            ink[x] = additive ? 255 - in[x] : in[x];
    } else if (h->cupsBitsPerPixel == 16 && h->cupsBitsPerColor == 16) {
        for (x = 0; x < w; x++) {
            unsigned v = in[2 * x]; /* big-endian high byte is fine */
            ink[x] = additive ? 255 - v : v;
        }
    } else if (h->cupsBitsPerPixel == 24 || h->cupsBitsPerPixel == 32) {
        unsigned step = h->cupsBitsPerPixel / 8;
        for (x = 0; x < w; x++) {
            const unsigned char *p = in + x * step;
            if (cs == CUPS_CSPACE_CMYK || cs == CUPS_CSPACE_KCMY) {
                unsigned k = cs == CUPS_CSPACE_CMYK ? p[3] : p[0];
                unsigned c = cs == CUPS_CSPACE_CMYK ? p[0] : p[1];
                unsigned m = cs == CUPS_CSPACE_CMYK ? p[1] : p[2];
                unsigned y = cs == CUPS_CSPACE_CMYK ? p[2] : p[3];
                unsigned v = k + (30 * c + 59 * m + 11 * y) / 100;
                ink[x] = v > 255 ? 255 : v;
            } else {
                unsigned lum = (30 * p[0] + 59 * p[1] + 11 * p[2]) / 100;
                ink[x] = 255 - lum;
            }
        }
    } else {
        die("Unsupported raster format: %u bits per pixel, color space %d",
            h->cupsBitsPerPixel, cs);
    }
}

/* ------------------------------------------------------------------------ */
/* Halftoning.  By default, HP's own ordered dither for the model (tables   */
/* in hp-halftone.h, measured from HP's filters), laid on the sheet from    */
/* its corner; otherwise serpentine Floyd-Steinberg on the 1200x600 grid,   */
/* or a plain threshold.  Pure black/white input stays exact, so text and   */
/* lines remain crisp.                                                      */
/* ------------------------------------------------------------------------ */

typedef struct {
    int w;            /* output (clipped) width in pixels */
    int *err_cur;     /* w + 2 entries */
    int *err_next;
    int row;
    const halftone_t *ht;   /* HP's table, or NULL */
    int ulx, uly;           /* sheet position of the image's corner (dots) */
} dither_t;

static const halftone_t *
find_halftone(const char *name)
{
    for (size_t i = 0; i < NHALFTONES; i++)
        if (!strcmp(Halftones[i].name, name))
            return &Halftones[i];
    return NULL;
}

static void
dither_init(dither_t *d, int w, int ulx, int uly)
{
    d->w = w;
    d->err_cur = calloc(w + 2, sizeof(int));
    d->err_next = calloc(w + 2, sizeof(int));
    d->row = 0;
    d->ht = NULL;
    d->ulx = ulx;
    d->uly = uly;
    if (!d->err_cur || !d->err_next)
        die("Out of memory");
    if (S.dither == DITHER_HP) {
        if (S.halftone_name[0] && !(d->ht = find_halftone(S.halftone_name)))
            msg("WARNING", "Unknown halftone \"%s\"; using diffusion",
                S.halftone_name);
    }
}

/* HP's ordered dither.  Each 600 dpi cell (2 dots, ulx is even) gets a
   2-bit value, the number of its thresholds at or below the cell's ink;
   the left dot is the high bit.  A cell whose two dots are both pure black
   or white keeps them as they are. */
static void
dither_row_hp(dither_t *d, const unsigned char *ink, unsigned char *out)
{
    const halftone_t *ht = d->ht;
    const unsigned char *trow = ht->t + (size_t)((d->row + d->uly) % ht->h) * ht->w * 3;
    int cell = (d->ulx / 2) % ht->w;

    for (int x = 0; x + 1 < d->w; x += 2) {
        int a = ink[x], b = ink[x + 1];
        int left, right;
        if ((a == 0 || a == 255) && (b == 0 || b == 255)) {
            left = a == 255;
            right = b == 255;
        } else {
            int m = (a + b + 1) >> 1;
            const unsigned char *t = trow + cell * 3;
            int v = (m >= t[0]) + (m >= t[1]) + (m >= t[2]);
            left = v >> 1;
            right = v & 1;
        }
        if (left)
            out[x >> 3] |= 0x80 >> (x & 7);
        if (right)
            out[(x + 1) >> 3] |= 0x80 >> ((x + 1) & 7);
        if (++cell == ht->w)
            cell = 0;
    }
    d->row++;
}

static void
dither_free(dither_t *d)
{
    free(d->err_cur);
    free(d->err_next);
}

/* ink[] has d->w entries; out is a packed MSB-first row (1 = black) */
static void
dither_row(dither_t *d, const unsigned char *ink, unsigned char *out)
{
    int w = d->w, x, dir = (d->row & 1) ? -1 : 1;
    int *cur = d->err_cur + 1, *nxt = d->err_next + 1;

    if (d->ht) {
        dither_row_hp(d, ink, out);
        return;
    }
    memset(d->err_next, 0, (w + 2) * sizeof(int));
    for (int i = 0; i < w; i++) {
        x = dir > 0 ? i : w - 1 - i;
        int v = ink[x];
        int on;
        if (S.dither == DITHER_THRESHOLD || v == 0 || v == 255) {
            on = v >= 128;
        } else {
            int val = v + cur[x] / 16;
            on = val >= 128;
            int e = val - (on ? 255 : 0);
            cur[x + dir] += e * 7;
            nxt[x - dir] += e * 3;
            nxt[x] += e * 5;
            nxt[x + dir] += e * 1;
        }
        if (on)
            out[x >> 3] |= 0x80 >> (x & 7);
    }
    int *t = d->err_cur;
    d->err_cur = d->err_next;
    d->err_next = t;
    d->row++;
}

/* ------------------------------------------------------------------------ */

static void
process_page(cups_raster_t *ras, cups_page_header2_t *h, int pageno)
{
    unsigned in_w = h->cupsWidth, in_h = h->cupsHeight;
    unsigned in_xres = h->HWResolution[0], in_yres = h->HWResolution[1];
    double w_pt = h->PageSize[0], h_pt = h->PageSize[1];
    const paper_t *paper;
    const int *clip;
    int ulx, uly, lrx, lry;
    page_geom_t g;
    int full_w, full_h;

    if (!in_w || !in_h || !in_xres || !in_yres)
        die("Bad raster page header");

#ifdef CUPS_RASTER_SYNCv2
    paper = find_paper(h->cupsPageSizeName, w_pt, h_pt);
#else
    paper = find_paper(NULL, w_pt, h_pt);
#endif
    clip = IS_ZJS(S.protocol) ? paper->zjs : paper->xqx;

    /* Full page size on the output grid.  Most RIPs (macOS cgpdftoraster,
       our tests) send a raster that covers the whole sheet.  Some
       (cups-filters on Linux) send only the imageable area; then the
       raster is placed on the sheet at the ImagingBoundingBox offset and
       everything outside it is white. */
    double rw_pt = in_w * 72.0 / in_xres, rh_pt = in_h * 72.0 / in_yres;
    long off_x = 0, off_y = 0;          /* raster origin, input pixels */
    if (w_pt > 0 && h_pt > 0 && (rw_pt < w_pt - 1.0 || rh_pt < h_pt - 1.0)) {
        full_w = (int)(w_pt * OUT_XRES / 72.0 + 0.5);
        full_h = (int)(h_pt * OUT_YRES / 72.0 + 0.5);
        double left = h->ImagingBoundingBox[0], top = 0;
        if (h->ImagingBoundingBox[3] > h->ImagingBoundingBox[1])
            top = h_pt - h->ImagingBoundingBox[3];
        else {
            left = h->Margins[0];
            top = h_pt - rh_pt - h->Margins[1];
            if (top < 0)
                top = 0;
        }
        off_x = (long)(left * in_xres / 72.0 + 0.5);
        off_y = (long)(top * in_yres / 72.0 + 0.5);
    } else {
        full_w = (int)((double)in_w * OUT_XRES / in_xres + 0.5);
        full_h = (int)((double)in_h * OUT_YRES / in_yres + 0.5);
    }

    ulx = clip[0];
    uly = clip[1];
    lrx = clip[2];
    lry = clip[3];
    lrx += ulx & 7;     /* left clip in whole bytes, as foo2zjs does */
    ulx &= ~7;

    g.paper_code = paper->code;
    g.real_w = full_w - ulx - lrx;
    g.h = full_h - uly - lry;
    if (g.real_w < 128 || g.h < 64)
        die("Page is too small (%dx%d)", g.real_w, g.h);
    g.jbig_w = (g.real_w + 127) & ~127;

    if (Verbose)
        msg("DEBUG", "Page %d: raster %ux%u @ %ux%u dpi, %u bpp, cs %d; "
            "paper %s (code %d); raster at %ld,%ld; image %dx%d "
            "(jbig width %d)", pageno, in_w, in_h, in_xres, in_yres,
            h->cupsBitsPerPixel, h->cupsColorSpace, paper->name, paper->code,
            off_x, off_y, g.real_w, g.h, g.jbig_w);

    size_t bpl = (size_t)g.jbig_w / 8;
    /* Like foo2zjs/foo2xqx, fill the last byte of each row completely even
       when the clipped width is not a multiple of 8. */
    int fill_w = (g.real_w + 7) & ~7;
    unsigned char *bitmap = calloc((size_t)g.h, bpl);
    unsigned char *inrow = malloc(h->cupsBytesPerLine);
    unsigned char *ink_in = malloc(in_w + 1);  /* [in_w] = white */
    unsigned char *ink_out = malloc((size_t)fill_w);
    int *xmap = malloc(sizeof(int) * (size_t)fill_w);
    if (!bitmap || !inrow || !ink_in || !ink_out || !xmap)
        die("Out of memory");

    /* Output column -> input column (nearest neighbour; at 2x this simply
       doubles each pixel, which then halftones at the finer pitch). */
    for (int x = 0; x < fill_w; x++) {
        long ix = (long)((x + ulx) * (double)in_xres / OUT_XRES) - off_x;
        if (off_x == 0 && off_y == 0 && ix >= (long)in_w)
            ix = in_w - 1;      /* full-page raster: clamp rounding */
        xmap[x] = (ix < 0 || ix >= (long)in_w) ? (int)in_w : (int)ix;
    }

    dither_t d;
    dither_init(&d, fill_w, ulx, uly);

    unsigned in_y = 0;
    int have_row = 0;
    long cur_src = -1;
    for (int y = 0; y < g.h && !Canceled; y++) {
        long src = (long)((y + uly) * (double)in_yres / OUT_YRES) - off_y;
        int blank = 0;
        if (src < 0)
            blank = 1, src = -1;
        else if (src >= (long)in_h) {
            if (off_x == 0 && off_y == 0)
                src = in_h - 1;
            else
                blank = 1, src = in_h - 1;
        }
        while (cur_src < src) {
            if (cupsRasterReadPixels(ras, inrow, h->cupsBytesPerLine) !=
                h->cupsBytesPerLine)
                die("Unexpected end of raster data on page %d", pageno);
            in_y++;
            cur_src++;
            have_row = 0;
        }
        if (blank)
            memset(ink_out, 0, (size_t)fill_w);
        else {
            if (!have_row) {
                row_to_ink(h, inrow, ink_in);
                ink_in[in_w] = 0;
                have_row = 1;
            }
            for (int x = 0; x < fill_w; x++)
                ink_out[x] = ink_in[xmap[x]];
        }
        dither_row(&d, ink_out, bitmap + (size_t)y * bpl);
    }
    /* Drain the rest of the page's raster data */
    while (in_y < in_h && !Canceled) {
        if (cupsRasterReadPixels(ras, inrow, h->cupsBytesPerLine) !=
            h->cupsBytesPerLine)
            die("Unexpected end of raster data on page %d", pageno);
        in_y++;
    }
    dither_free(&d);

    if (!Canceled)
        encode_and_write_page(&g, bitmap);

    free(bitmap);
    free(inrow);
    free(ink_in);
    free(ink_out);
    free(xmap);
}

int
main(int argc, char *argv[])
{
    int fd = 0;
    cups_raster_t *ras;
    cups_page_header2_t header;
    int num_options = 0;
    cups_option_t *options = NULL;
    ppd_file_t *ppd = NULL;
    int page = 0;

    if (argc == 2 && !strcmp(argv[1], "--version")) {
        printf("rastertohpjbig %s\n", HPJBIG_VERSION);
        return 0;
    }
    if (argc < 6 || argc > 7) {
        fprintf(stderr, "Usage: %s job-id user title copies options [file]\n",
                argv[0]);
        return 1;
    }

    setbuf(stderr, NULL);
    Verbose = getenv("HPJBIG_DEBUG") != NULL;
    signal(SIGTERM, on_cancel);
    signal(SIGPIPE, SIG_IGN);

    num_options = cupsParseOptions(argv[5], 0, &options);
    if (getenv("PPD")) {
        ppd = ppdOpenFile(getenv("PPD"));
        if (ppd) {
            ppdMarkDefaults(ppd);
            cupsMarkOptions(ppd, num_options, options);
        } else {
            msg("WARNING", "Unable to open PPD file %s", getenv("PPD"));
        }
    }
    load_settings(ppd, num_options, options);
    msg("DEBUG", "rastertohpjbig %s: protocol=%s density=%d economode=%d "
        "media=%d source=%d", HPJBIG_VERSION,
        S.protocol == PROTO_ZJS ? "zjs" : S.protocol == PROTO_ZJS1 ? "zjs1" : "xqx", S.density, S.economode,
        S.media, S.source);

    if (argc == 7 && (fd = open(argv[6], O_RDONLY)) < 0)
        die("Unable to open raster file %s: %s", argv[6], strerror(errno));

    ras = cupsRasterOpen(fd, CUPS_RASTER_READ);
    if (!ras)
        die("Unable to read raster data");

    Out = stdout;

    while (!Canceled && cupsRasterReadHeader2(ras, &header)) {
        page++;
        if (page == 1) {
            maybe_send_firmware();
            start_doc();
        }
        fprintf(stderr, "PAGE: %d 1\n", page);
        process_page(ras, &header, page);
        fflush(Out);
    }

    if (page > 0)
        end_doc();
    else
        msg("WARNING", "No pages found in the raster data");
    fflush(Out);

    cupsRasterClose(ras);
    if (fd)
        close(fd);
    if (ppd)
        ppdClose(ppd);
    cupsFreeOptions(num_options, options);

    if (Canceled)
        return 1;
    msg("INFO", "Ready to print.");
    return 0;
}
