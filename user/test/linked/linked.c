// SPDX-License-Identifier: BSD-3-Clause

// A program with shared libraries (D124, linkmap(6)): libfirst.so, which
// it is linked against, and libsecond.so, which that needs. The process
// that starts it finds both in bootfs's lib/ and binds them; this checks
// what it did. In C because the libraries' checks are of C's linkage: a
// variable shared by a copy relocation, `_Thread_local`, constructors.

#include <link.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>

extern int first_shared;
extern _Thread_local int first_local;
int first_from_second(void);
int first_read_shared(void);
int *first_local_address(void);
char *first_copy(const char *text);
const char *second_aligned(void);

static int failures;
static void check(int ok, const char *what) {
  if (ok) return;
  printf("linked-test: FAILED: %s\n", what);
  failures++;
}

static int ready;
__attribute__((constructor)) static void initialize(void) { ready = first_from_second(); }

static _Thread_local long own = 5;

static int objects, thread_local_objects;
static int each_object(struct dl_phdr_info *info, size_t size, void *data) {
  (void)size;
  const char **names = data;
  if (objects < 3) names[objects] = info->dlpi_name;
  objects++;
  if (info->dlpi_tls_modid) thread_local_objects++;
  return 0;
}

// The calling thread's TLS starts as the images, whatever another wrote.
static void *fresh(void *unused) {
  (void)unused;
  int ok = own == 5 && first_local == 21 && *first_local_address() == 21 && memcmp(second_aligned(), "xyz", 3) == 0 &&
           ((uintptr_t)second_aligned() & 63) == 0;
  first_local = 1;
  return (void *)(intptr_t)ok;
}

int main(void) {
  check(ready == 33, "each initializer after those of the libraries it needs");
  check(first_shared == 11, "a library's variable, copied into the program");
  first_shared = 12;
  check(first_read_shared() == 12, "and one variable to both");
  check(&first_local == first_local_address(), "one thread-local variable to both");
  check(fresh(0) != 0, "the first thread's TLS from the images");
  pthread_t thread;
  void *ok = 0;
  check(pthread_create(&thread, 0, fresh, 0) == 0 && pthread_join(thread, &ok) == 0 && ok, "another thread's too");
  char *copy = first_copy("one heap");
  check(copy && strcmp(copy, "one heap") == 0, "a library's allocation");
  free(copy);
  const char *names[3] = {0};
  dl_iterate_phdr(each_object, names);
  check(objects == 3 && strcmp(names[0], "") == 0 && strcmp(names[1], "libfirst.so") == 0 &&
            strcmp(names[2], "libsecond.so") == 0,
        "dl_iterate_phdr: the program, then its libraries in load order");
  check(thread_local_objects == 3, "and which have TLS");
  uintptr_t code = (uintptr_t)first_read_shared & ~(uintptr_t)4095;
  check(mprotect((void *)code, 4096, PROT_READ | PROT_WRITE) == -1, "a library's code can't be made writable");
  puts(failures ? "linked-test: FAILED" : "linked-test: passed");
  return failures != 0;
}
