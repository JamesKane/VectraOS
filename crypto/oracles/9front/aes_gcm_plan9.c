// SPDX-License-Identifier: BSD-3-Clause

// libsec's aes_gcm.c, unchanged (it is included below, and excluded from the
// build as a file of its own), with Plan 9's 32-bit long (D89). Its gfmul
// makes a mask from a bit with `((long)Y[i>>5] << 31-(i&31)) >> 31`, which
// is all ones or zeros only when long is 32 bits wide; on this host's 64-bit
// long it is the bits above instead, and the tag is wrong. os.h is read
// first, so the system headers see the real long.

#include "os.h"
#define long int
#include "aes_gcm.c"
#undef long
