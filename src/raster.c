/* SPDX-License-Identifier: Apache-2.0 */
/* CUPS raster rows to ink, and halftoning to the printer's 1-bit grid. */

#include <stdlib.h>
#include <string.h>

#include "hp-halftone.h"

/* ------------------------------------------------------------------------ */
/* Raster input -> "ink" (0 = white .. 255 = full black) at input res       */
/* ------------------------------------------------------------------------ */

int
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
        return -1;
    }
    return 0;
}

/* ------------------------------------------------------------------------ */
/* Halftoning.  By default, HP's own ordered dither for the model (tables   */
/* in hp-halftone.h, measured from HP's filters), laid on the sheet from    */
/* its corner; otherwise serpentine Floyd-Steinberg on the 1200x600 grid,   */
/* or a plain threshold.  Pure black/white input stays exact, so text and   */
/* lines remain crisp.                                                      */
/* ------------------------------------------------------------------------ */

const halftone_t *
find_halftone(const char *name)
{
    for (size_t i = 0; i < NHALFTONES; i++)
        if (!strcmp(Halftones[i].name, name))
            return &Halftones[i];
    return NULL;
}

int
dither_init(dither_t *d, int w, int mode, const halftone_t *ht, int ulx, int uly)
{
    d->w = w;
    d->err_cur = calloc(w + 2, sizeof(int));
    d->err_next = calloc(w + 2, sizeof(int));
    d->row = 0;
    d->mode = mode;
    d->ht = mode == DITHER_HP ? ht : NULL;
    d->ulx = ulx;
    d->uly = uly;
    return d->err_cur && d->err_next ? 0 : -1;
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

void
dither_free(dither_t *d)
{
    free(d->err_cur);
    free(d->err_next);
}

/* ink[] has d->w entries; out is a packed MSB-first row (1 = black) */
void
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
        if (d->mode == DITHER_THRESHOLD || v == 0 || v == 255) {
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

