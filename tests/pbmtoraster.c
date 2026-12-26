/* SPDX-License-Identifier: Apache-2.0 */
/*
 * pbmtoraster - test helper: wrap raw PBM (P4) pages into a CUPS raster
 * stream, 1 bit per pixel, black = 1 (CUPS_CSPACE_K), and raw PGM (P5,
 * maxval 255) pages into 8-bit gray, white = 255 (CUPS_CSPACE_W).
 * PBMTORASTER_BOX="left bottom right top" (points) sets ImagingBoundingBox.
 * A page size of 0 0 takes each page's size from its pixels, and the name
 * "-" leaves cupsPageSizeName empty (for jobs with pages of several sizes).
 *
 *   pbmtoraster XRES YRES PAGEWIDTH_PT PAGEHEIGHT_PT PAGESIZENAME < in.pbm > out.ras
 */
#include <cups/raster.h>
#include <ctype.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int
getnum(FILE *fp)
{
    int c, v = 0;
    do {
        c = getc(fp);
        if (c == '#')
            while ((c = getc(fp)) != EOF && c != '\n')
                ;
    } while (c != EOF && !isdigit(c));
    if (c == EOF)
        return -1;
    while (c != EOF && isdigit(c)) {
        v = v * 10 + (c - '0');
        c = getc(fp);
    }
    return v;
}

int
main(int argc, char **argv)
{
    if (argc != 6) {
        fprintf(stderr, "usage: %s xres yres wpt hpt name < pbm > ras\n", argv[0]);
        return 1;
    }
    unsigned xres = atoi(argv[1]), yres = atoi(argv[2]);
    cups_raster_t *r = cupsRasterOpen(1, CUPS_RASTER_WRITE);
    int pages = 0;

    for (;;) {
        int c1 = getc(stdin), c2;
        while (c1 != EOF && isspace(c1))
            c1 = getc(stdin);
        if (c1 == EOF)
            break;
        c2 = getc(stdin);
        if (c1 != 'P' || (c2 != '4' && c2 != '5')) {
            fprintf(stderr, "not a P4 pbm or P5 pgm\n");
            return 1;
        }
        int gray = c2 == '5';
        int w = getnum(stdin), h = getnum(stdin);
        if (gray && getnum(stdin) != 255) {
            fprintf(stderr, "pgm maxval must be 255\n");
            return 1;
        }
        /* single whitespace already consumed by getnum */
        cups_page_header2_t hd;
        memset(&hd, 0, sizeof(hd));
        hd.HWResolution[0] = xres;
        hd.HWResolution[1] = yres;
        hd.PageSize[0] = atoi(argv[3]) ? (unsigned)atoi(argv[3]) : w * 72 / xres;
        hd.PageSize[1] = atoi(argv[4]) ? (unsigned)atoi(argv[4]) : h * 72 / yres;
        hd.cupsWidth = w;
        hd.cupsHeight = h;
        hd.cupsBitsPerColor = gray ? 8 : 1;
        hd.cupsBitsPerPixel = gray ? 8 : 1;
        hd.cupsBytesPerLine = gray ? w : (w + 7) / 8;
        hd.cupsColorOrder = CUPS_ORDER_CHUNKED;
        hd.cupsColorSpace = gray ? CUPS_CSPACE_W : CUPS_CSPACE_K;
        const char *box = getenv("PBMTORASTER_BOX");
        if (box)
            sscanf(box, "%u %u %u %u", &hd.ImagingBoundingBox[0], &hd.ImagingBoundingBox[1],
                   &hd.ImagingBoundingBox[2], &hd.ImagingBoundingBox[3]);
        hd.cupsNumColors = 1;
        hd.NumCopies = 1;
        if (strcmp(argv[5], "-"))
            snprintf(hd.cupsPageSizeName, sizeof(hd.cupsPageSizeName), "%s", argv[5]);
        cupsRasterWriteHeader2(r, &hd);
        unsigned char *row = malloc(hd.cupsBytesPerLine);
        for (int y = 0; y < h; y++) {
            if (fread(row, 1, hd.cupsBytesPerLine, stdin) != hd.cupsBytesPerLine) {
                fprintf(stderr, "short pbm\n");
                return 1;
            }
            cupsRasterWritePixels(r, row, hd.cupsBytesPerLine);
        }
        free(row);
        pages++;
    }
    cupsRasterClose(r);
    fprintf(stderr, "wrote %d page(s)\n", pages);
    return 0;
}
