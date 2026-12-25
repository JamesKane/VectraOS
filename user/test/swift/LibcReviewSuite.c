// SPDX-License-Identifier: BSD-3-Clause

// What the libc's review (wave 5 of docs/review.md) found and only C can
// say: variadic calls, and a descriptor of a program's own under the
// libc's file calls. C because those are variadic or weak (principle 28's
// exceptions); LibcReviewSuite.swift names each check.
//
// The descriptor 100 is a pipe: read gives a fixed text, lseek says ESPIPE.
// The libc's own read, lseek and close are weak and fail for every
// descriptor (native/files.c), so these stand in for them here; other
// descriptors fail as theirs do (EBADF).

#include <errno.h>
#include <math.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

enum { PIPE_FD = 100 };
static const char pipe_text[] = "hello world\n";
static size_t pipe_at;

ssize_t read(int fd, void *buffer, size_t count) {
  if (fd != PIPE_FD) {
    errno = EBADF;
    return -1;
  }
  size_t left = sizeof pipe_text - 1 - pipe_at;
  size_t k = count < left ? count : left;
  memcpy(buffer, pipe_text + pipe_at, k);
  pipe_at += k;
  return (ssize_t)k;
}

static int seeked_to_end;

off_t lseek(int fd, off_t offset, int whence) {
  (void)offset;
  if (fd == PIPE_FD && whence == SEEK_END) seeked_to_end = 1;
  errno = fd == PIPE_FD ? ESPIPE : EBADF;
  return -1;
}

int close(int fd) {
  if (fd != PIPE_FD) {
    errno = EBADF;
    return -1;
  }
  return 0;
}

// sprintf is vsprintf with no limit: it writes the text and its NUL.
int libc_review_sprintf(void) {
  char buffer[16];
  memset(buffer, 'x', sizeof buffer);
  int n = sprintf(buffer, "%d-%s", 42, "ab");
  return n == 5 && strcmp(buffer, "42-ab") == 0;
}

// snprintf with a limit past INT64_MAX is a limit, not a negative one.
int libc_review_snprintf_huge(void) {
  char buffer[16];
  memset(buffer, 'x', sizeof buffer);
  int n = snprintf(buffer, (size_t)1 << 63, "%s", "ab");
  return n == 2 && strcmp(buffer, "ab") == 0;
}

// A size no heap has fails with NULL: malloc((size_t)-1) is not a block.
int libc_review_malloc_max(void) {
  void *p = malloc(SIZE_MAX);
  if (p == NULL) return 1;
  free(p);
  return 0;
}

// Nor does realloc grow a block to it: NULL, and the block is still there.
int libc_review_realloc_max(void) {
  char *p = malloc(16);
  if (p == NULL) return 0;
  memcpy(p, "kept", 5);
  void *q = realloc(p, SIZE_MAX);
  if (q != NULL) return 0;
  int kept = memcmp(p, "kept", 5) == 0;
  free(p);
  return kept;
}

// fflush of a stream that can't seek keeps what it read ahead: the next
// byte is the one after the last the program took.
int libc_review_flush_pipe(void) {
  pipe_at = 0;
  FILE *f = fdopen(PIPE_FD, "r");
  if (f == NULL) return 0;
  int first = fgetc(f);
  int flushed = fflush(NULL);
  int second = fgetc(f);
  fclose(f);
  return first == 'h' && flushed == 0 && second == 'e';
}

// The same by fflush(f).
int libc_review_flush_pipe_stream(void) {
  pipe_at = 0;
  FILE *f = fdopen(PIPE_FD, "r");
  if (f == NULL) return 0;
  int first = fgetc(f);
  int flushed = fflush(f);
  int second = fgetc(f);
  fclose(f);
  return first == 'h' && flushed == 0 && second == 'e';
}

// A stream fdopen'd "a" puts its writes at the end of the file whether or
// not the descriptor was opened O_APPEND: the flush seeks to the end first
// (the fake descriptor's write then fails, which the stream reports).
int libc_review_fdopen_append(void) {
  seeked_to_end = 0;
  FILE *f = fdopen(PIPE_FD, "a");
  if (f == NULL) return 0;
  fputc('x', f);
  fflush(f);
  int ok = seeked_to_end;
  clearerr(f);
  fclose(f);
  return ok;
}

// fwrite and fread of a size times a count that overflows size_t do nothing,
// set the stream's error and say EOVERFLOW.
int libc_review_size_times_count(void) {
  char byte = 0;
  errno = 0;
  size_t wrote = fwrite(&byte, SIZE_MAX / 2, 3, stdout);
  int write_ok = wrote == 0 && errno == EOVERFLOW && ferror(stdout);
  clearerr(stdout);
  errno = 0;
  size_t got = fread(&byte, SIZE_MAX / 2, 3, stdin);
  int read_ok = got == 0 && errno == EOVERFLOW && ferror(stdin);
  clearerr(stdin);
  return write_ok && read_ok;
}

// getline reads the pipe's one line into a buffer of malloc's that it grows;
// the end of the input then is -1.
int libc_review_getline(void) {
  pipe_at = 0;
  FILE *f = fdopen(PIPE_FD, "r");
  if (f == NULL) return 0;
  char *line = NULL;
  size_t size = 0;
  ssize_t n = getline(&line, &size, f);
  int ok = n == 12 && size >= 13 && strcmp(line, "hello world\n") == 0;
  ok = ok && getline(&line, &size, f) == -1;
  free(line);
  fclose(f);
  return ok;
}

// getdelim stops after its delimiter; perror writes without faulting.
int libc_review_getdelim(void) {
  pipe_at = 0;
  FILE *f = fdopen(PIPE_FD, "r");
  if (f == NULL) return 0;
  char *line = NULL;
  size_t size = 0;
  ssize_t n = getdelim(&line, &size, ' ', f);
  int ok = n == 6 && strcmp(line, "hello ") == 0;
  free(line);
  fclose(f);
  errno = ENOENT;
  perror("libc review");
  return ok;
}

// The maths <math.h> gained: through the C names, as a program calls them.
int libc_review_math(int which) {
  volatile double three = 3, four = 4, minus_eight = -8, nan = __builtin_nan(""), half = -2.5;
  switch (which) {
    case 0: return hypot(three, four) == 5 && sqrt(four) == 2 && sqrtf((float)three * 0.75f) == 1.5f;
    case 1: return cbrt(minus_eight) == -2;
    case 2: return fmax(nan, three) == 3 && fmax(three, four) == 4;
    case 3: return fmin(three, four) == 3 && fmin(nan, four) == 4;
    case 5: {  // asin and acos take a square root, which was the argument itself
      volatile double nine_tenths = 0.9;
      double a = asin(nine_tenths) - 1.1197695149986342, b = acos(nine_tenths) - 0.45102681179626236;
      return fabs(a) < 4e-16 && fabs(b) < 4e-16;
    }
    default: return lround(half) == -3;
  }
}

static void *touch_stack(void *size) {
  volatile char block[700 * 1024];
  for (size_t i = 0; i < (size_t)size; i += 4096) block[i] = 1;
  return block[0] == 1 ? size : NULL;
}

// A thread made with a stack size has one that big: 700 KiB of stack does not
// fit the default 256 KiB, and fits what the attribute object asked for.
int libc_review_stack_size(void) {
  pthread_attr_t attr;
  size_t asked = 0;
  if (pthread_attr_init(&attr) != 0 || pthread_attr_setstacksize(&attr, 1 << 20) != 0) return 0;
  if (pthread_attr_getstacksize(&attr, &asked) != 0 || asked != (1 << 20)) return 0;
  pthread_t thread;
  void *result = NULL;
  if (pthread_create(&thread, &attr, touch_stack, (void *)(size_t)(600 * 1024)) != 0) return 0;
  if (pthread_join(thread, &result) != 0) return 0;
  return result == (void *)(size_t)(600 * 1024);
}

// strtok walks its tokens over its one saved place.
int libc_review_strtok(void) {
  char text[] = " a,b ,, c";
  char *a = strtok(text, " ,");
  char *b = strtok(NULL, " ,");
  char *c = strtok(NULL, " ,");
  return a != NULL && b != NULL && c != NULL && strcmp(a, "a") == 0 && strcmp(b, "b") == 0 && strcmp(c, "c") == 0 &&
         strtok(NULL, " ,") == NULL;
}

// The retain the compiler calls for a String's object (system/sys/floor/bridge.c), which only C can name: Swift has a
// declaration of its own.
void *swift_bridgeObjectRetain(void *object);
void *swift_bridgeObjectRetain_n(void *object, uint32_t n);
uint64_t floor_bridge_retain(uint64_t object) { return (uint64_t)(uintptr_t)swift_bridgeObjectRetain((void *)(uintptr_t)object); }
uint64_t floor_bridge_retain_n(uint64_t object, uint32_t n) {
  return (uint64_t)(uintptr_t)swift_bridgeObjectRetain_n((void *)(uintptr_t)object, n);
}
