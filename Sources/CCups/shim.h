/* The libcups API the Swift tools use: raster input, PPD options and the
   side channel to the backend.  This is the only C the filter calls. */
/* The PPD API is marked deprecated, which Swift turns into "unavailable".
   CUPS lets the caller define the marker away, and still ships the API. */
#ifndef _PPD_DEPRECATED
#define _PPD_DEPRECATED
#endif
#include <cups/cups.h>
#include <cups/ppd.h>
#include <cups/raster.h>
#include <cups/sidechannel.h>
