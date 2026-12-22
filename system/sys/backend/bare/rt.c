// The C symbols the compiler and Embedded Swift's runtime call from user programs (memcpy and its kin). C because they are the compiler's
// own calls and must not be compiled into calls to themselves (-fno-builtin).
typedef unsigned long size_t;
void *memcpy(void *d, const void *s, size_t n) { unsigned char *a = d; const unsigned char *b = s; while (n--) *a++ = *b++; return d; }
void *memmove(void *d, const void *s, size_t n) {
    unsigned char *a = d; const unsigned char *b = s;
    if (a < b) { while (n--) *a++ = *b++; } else { a += n; b += n; while (n--) *--a = *--b; }
    return d;
}
void *memset(void *d, int c, size_t n) { unsigned char *a = d; while (n--) *a++ = (unsigned char)c; return d; }
int memcmp(const void *x, const void *y, size_t n) {
    const unsigned char *a = x, *b = y;
    while (n--) { if (*a != *b) return *a - *b; a++; b++; }
    return 0;
}

// The static area the heap uses until the program knows its Domain: 128 KiB of zeroed memory in the image (.bss).
static unsigned long boot_heap[16384];
unsigned long ath_boot_heap(void) { return (unsigned long)boot_heap; }

/* The two libm calls Embedded Swift emits for Float rounding where the target has no rounding instruction (amd64's
 * baseline); the floats the desktop rounds are far below 2^23, so truncating through int32 is exact. */
float ceilf(float x) {
    if (!(x > -8388608.0f && x < 8388608.0f)) return x;
    float t = (float)(int)x;
    return t < x ? t + 1.0f : t;
}

float roundf(float x) {
    if (!(x > -8388608.0f && x < 8388608.0f)) return x;
    return x < 0.0f ? -(float)(int)(-x + 0.5f) : (float)(int)(x + 0.5f);
}
