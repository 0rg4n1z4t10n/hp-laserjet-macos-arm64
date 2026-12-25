/* SPDX-License-Identifier: Apache-2.0 */
/* The libcups API the Swift tools use: raster input, PPD options and the
   side channel to the backend.  This is the only C the filter calls. */
#include <cups/cups.h>
#include <cups/ppd.h>
#include <cups/raster.h>
#include <cups/sidechannel.h>
