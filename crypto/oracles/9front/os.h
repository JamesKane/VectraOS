// SPDX-License-Identifier: BSD-3-Clause

// Plan 9's u.h and libc.h, as much as libsec's oracle files need, on
// Linux (D89). In C because libsec is: 9front's own code, compiled
// unchanged beside this header, for the crypto tests only (never the
// device, D4). Plan 9's ulong is 32 bits on every arch, and so is this
// one: aes.c keeps its round keys in ulongs, in storage sized for 32-bit
// ones. Elsewhere libsec uses ulong for lengths and counts, which the
// tests keep far below 4 GiB. The fixed-width types are exact.

#pragma once
#include <assert.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

typedef unsigned char uchar;
typedef unsigned short ushort;
typedef unsigned int uint;
// glibc names its own 64-bit ulong (sys/types.h, already included): this one
// goes by another name.
#define ulong plan9_ulong
typedef unsigned int ulong;
typedef long long vlong;
typedef unsigned long long uvlong;
typedef uint8_t u8int;
typedef uint16_t u16int;
typedef uint32_t u32int;
typedef uint64_t u64int;
typedef uintptr_t uintptr;
typedef int Rune;

#define nil ((void *)0)
#define nelem(x) (sizeof(x) / sizeof((x)[0]))
#define USED(x) ((void)(x))

void sysfatal(char *, ...);

static inline void *mallocz(ulong n, int clear) { return clear ? calloc(1, n) : malloc(n); }

// libmp (the public-key oracle's big integers, 9front's own files, unchanged):
// its limb type is 32 bits, as on 386, and its port code does the
// double-width arithmetic in uvlong.
typedef u32int mpdigit;
#define setmalloctag(p, t) ((void)(p), (void)(t))
#define setrealloctag(p, t) ((void)(p), (void)(t))
#define getcallerpc(x) ((uintptr_t)0)
typedef struct Fmt Fmt;
// libc's character decoders: strtomp reads hex; its base 32 and 64 are never used here.
static inline int dec16chr(int c) {
  if (c >= '0' && c <= '9') return c - '0';
  if (c >= 'a' && c <= 'f') return c - 'a' + 10;
  if (c >= 'A' && c <= 'F') return c - 'A' + 10;
  return 255 + 256;
}
static inline int dec32chr(int c) { (void)c; return -1; }
static inline int dec64chr(int c) { (void)c; return -1; }
static inline int dec32(uchar *o, int n, char *s, int m) { (void)o; (void)n; (void)s; (void)m; return -1; }
static inline int dec64(uchar *o, int n, char *s, int m) { (void)o; (void)n; (void)s; (void)m; return -1; }
static inline int werrstr(const char *f, ...) { (void)f; return -1; }
