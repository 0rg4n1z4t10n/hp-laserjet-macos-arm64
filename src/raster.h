/* SPDX-License-Identifier: Apache-2.0 */
/* CUPS raster rows to ink, and halftoning to the printer's 1-bit grid. */

#ifndef HPJBIG_RASTER_H
#define HPJBIG_RASTER_H

#include <cups/raster.h>

typedef struct {
    const char *name;
    int w, h;                    /* cells across, rows down */
    const unsigned char *t;      /* 3 thresholds per cell */
} halftone_t;

enum { DITHER_HP, DITHER_DIFFUSION, DITHER_THRESHOLD };

typedef struct {
    int w;            /* output (clipped) width in pixels */
    int *err_cur;     /* w + 2 entries */
    int *err_next;
    int row;
    int mode;         /* DITHER_HP, DITHER_DIFFUSION or DITHER_THRESHOLD */
    const halftone_t *ht;   /* HP's table, or NULL */
    int ulx, uly;           /* sheet position of the image's corner (dots) */
} dither_t;

/* Returns -1 for a raster format it cannot read. */
int row_to_ink(const cups_page_header2_t *h, const unsigned char *in,
               unsigned char *ink);
const halftone_t *find_halftone(const char *name);
/* Returns -1 when out of memory. */
int dither_init(dither_t *d, int w, int mode, const halftone_t *ht, int ulx, int uly);
void dither_row(dither_t *d, const unsigned char *ink, unsigned char *out);
void dither_free(dither_t *d);

#endif
