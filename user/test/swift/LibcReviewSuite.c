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

off_t lseek(int fd, off_t offset, int whence) {
  (void)offset;
  (void)whence;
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

// malloc's failure is ENOMEM (POSIX XSH), as strdup's comment says.
int libc_review_malloc_errno(void) {
  errno = 0;
  void *p = malloc((size_t)1 << 60);
  if (p != NULL) {
    free(p);
    return 0;
  }
  return errno == ENOMEM;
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
