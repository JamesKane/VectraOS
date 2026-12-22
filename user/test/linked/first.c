// SPDX-License-Identifier: BSD-3-Clause

// A library linked.c is linked against (D124), which itself needs
// second.c's: data the program shares, a thread-local variable, an
// initializer that needs the second library's to have run, and the heap,
// which is the program's. In C because `_Thread_local` and `constructor`
// are C's.

#include <stdlib.h>
#include <string.h>

int second_value(void);

int first_shared = 11;
_Thread_local int first_local = 21;
static int from_second;

__attribute__((constructor)) static void initialize(void) { from_second = second_value(); }

int first_from_second(void) { return from_second; }
int first_read_shared(void) { return first_shared; }
int *first_local_address(void) { return &first_local; }

char *first_copy(const char *text) {
  char *copy = malloc(strlen(text) + 1);
  return copy ? strcpy(copy, text) : 0;
}
