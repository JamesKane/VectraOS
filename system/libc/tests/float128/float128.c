// SPDX-License-Identifier: BSD-3-Clause

// glibc's binary128 conversions, for the tests that compare our long double
// with them. Only glibc has strtof128 and strfromf128 (and a _Float128 to
// pass them): elsewhere these are stubs that fail, and the tests that call
// them are skipped there (LongDoubleTests, `.enabled(if: hasGlibcFloat128)`).

#define __STDC_WANT_IEC_60559_TYPES_EXT__ 1
#include <stdlib.h>
#include <string.h>

#include "td_float128.h"

#ifdef __GLIBC__

void td_strtof128(const char *s, char **end, unsigned char out[16]) {
  _Float128 v = strtof128(s, end);
  memcpy(out, &v, 16);
}

int td_strfromf128(char *buffer, size_t size, const char *format, const unsigned char bits[16]) {
  _Float128 v;
  memcpy(&v, bits, 16);
  return strfromf128(buffer, size, format, v);
}

int td_has_float128(void) { return 1; }

#else

void td_strtof128(const char *s, char **end, unsigned char out[16]) {
  memset(out, 0, 16);
  if (end) *end = (char *)s;
}

int td_strfromf128(char *buffer, size_t size, const char *format, const unsigned char bits[16]) {
  (void)buffer; (void)size; (void)format; (void)bits;
  return -1;
}

int td_has_float128(void) { return 0; }

#endif
