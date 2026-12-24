// SPDX-License-Identifier: BSD-3-Clause

// The runtime's per-process state (Runtime in Start.swift), as C globals
// (M5k). Swift globals don't do here: Embedded Swift copies the code that
// uses another module's global into each client, and with it a weak,
// protected copy of the global's storage, so a shared object loaded with
// dlopen would read its own copy, never set. A C global is one symbol,
// which a library imports from the program.

#include "td_native.h"

uint64_t td_runtime_domain;
uint64_t td_runtime_sched;
uint64_t td_runtime_startup;
uint64_t td_runtime_link_map;

int64_t td_monotonic(void);

// UTC now: the seconds the machine's clock gave, and the counter's ticks
// since it was that time (abi.h's support page); the monotonic clock where
// the machine has no clock. The two are read again if the kernel was setting
// them.
int64_t td_utc_now(void) {
  uint64_t seconds, at, before, hz = td_support(ATH_SUPPORT_COUNTER_HZ);
  do {
    while ((before = td_support(ATH_SUPPORT_UTC_SEQUENCE)) & 1) {}
    __atomic_thread_fence(__ATOMIC_ACQUIRE);
    seconds = td_support(ATH_SUPPORT_UTC_SECONDS);
    at = td_support(ATH_SUPPORT_UTC_COUNTER);
    __atomic_thread_fence(__ATOMIC_ACQUIRE);
  } while (td_support(ATH_SUPPORT_UTC_SEQUENCE) != before);
  if (seconds == 0 || hz == 0) return td_monotonic();
  uint64_t ticks = td_counter() - at;
  return (int64_t)((seconds + ticks / hz) * 1000000000 + ticks % hz * 1000000000 / hz);
}

// C's environment (POSIX's environ): the floor's start points it at the
// startup block's strings, as Start.swift keeps them.
char **environ;

// The program's initializers, which C, C++ and a full Swift runtime (its
// swiftrt.o registers the program's metadata) leave in .preinit_array and
// .init_array: run before main, in order. ld.lld defines the bounds. A
// linked program's libraries' come between its preinit and init arrays,
// each library's DT_INIT then DT_INIT_ARRAY, in the order its record
// gives (init_rank: a library after those it needs, D124).
extern void (*__preinit_array_start[])(void) __attribute__((weak));
extern void (*__preinit_array_end[])(void) __attribute__((weak));
extern void (*__init_array_start[])(void) __attribute__((weak));
extern void (*__init_array_end[])(void) __attribute__((weak));

// The libc's dispatch table (D128), set for the CPU before any initializer
// runs; weak, for a program without the libc.
extern void td_libc_dispatch_select(void) __attribute__((weak));

void td_run_initializers(void) {
  if (td_libc_dispatch_select) td_libc_dispatch_select();
  for (void (**f)(void) = __preinit_array_start; f < __preinit_array_end; f++) (*f)();
  const croi_link_map_t *map = (const croi_link_map_t *)(uintptr_t)td_runtime_link_map;
  if (map) {
    const croi_link_object_t *objects = (const croi_link_object_t *)(map + 1);
    for (uint64_t rank = 0; rank < map->count; rank++) {
      const croi_link_object_t *o = 0;
      for (uint64_t i = 1; i < map->count; i++)
        if (objects[i].init_rank == rank) o = &objects[i];
      if (!o) continue;  // the program's turn: its arrays follow
      if (o->init) ((void (*)(void))(uintptr_t)o->init)();
      void (**f)(void) = (void (**)(void))(uintptr_t)o->init_array;
      for (uint64_t j = 0; j < o->init_array_count; j++)
        if (f[j] && f[j] != (void (*)(void))-1) f[j]();
    }
  }
  for (void (**f)(void) = __init_array_start; f < __init_array_end; f++) (*f)();
}

// atexit (C23 §7.24.4.2) and the C++ ABI's __cxa_atexit, which a full Swift
// runtime and C++ static objects register with: run last first by exit. A
// fixed table (C23 asks for room for 32); one registered past it is refused.
enum { exit_handlers_max = 64 };
static struct {
  void (*f)(void *);
  void *arg;
} exit_handlers[exit_handlers_max];
static int exit_handler_count;
static td_lock_t exit_handlers_lock;  // the table, not the handlers: they run unlocked

int __cxa_atexit(void (*f)(void *), void *arg, void *dso) {
  (void)dso;
  td_lock_acquire(&exit_handlers_lock);
  int refused = exit_handler_count == exit_handlers_max;
  if (!refused) {
    exit_handlers[exit_handler_count].f = f;
    exit_handlers[exit_handler_count].arg = arg;
    exit_handler_count++;
  }
  td_lock_release(&exit_handlers_lock);
  return refused ? -1 : 0;
}

static void call_plain(void *f) { ((void (*)(void))f)(); }
int atexit(void (*f)(void)) { return __cxa_atexit(call_plain, (void *)f, 0); }

// Each handler is taken off the table by one caller, so two threads ending the
// process run each once between them.
void td_run_exit_handlers(void) {
  for (;;) {
    td_lock_acquire(&exit_handlers_lock);
    if (exit_handler_count == 0) {
      td_lock_release(&exit_handlers_lock);
      return;
    }
    exit_handler_count--;
    void (*f)(void *) = exit_handlers[exit_handler_count].f;
    void *arg = exit_handlers[exit_handler_count].arg;
    td_lock_release(&exit_handlers_lock);
    f(arg);
  }
}

// The notes a process raises on itself (td_native.h's td_note). The block's
// word at 24 says that the thread is in the handler (Thread.swift).
static bool (*note_handler)(const char *);

bool td_notify(bool (*handler)(const char *)) {
  bool (*none)(const char *) = 0;
  return __atomic_compare_exchange_n(&note_handler, &none, handler, 0, __ATOMIC_RELEASE, __ATOMIC_RELAXED);
}

void td_note(const char *text) {
  uint64_t *handling = (uint64_t *)(td_thread_block() + 24);
  if (*handling) return;
  bool (*handler)(const char *) = __atomic_load_n(&note_handler, __ATOMIC_ACQUIRE);
  if (handler) {
    *handling = 1;
    bool taken = handler(text);
    *handling = 0;
    if (taken) return;
  }
  td_note_end(text);
}

void td_closed_pipe(void) { td_note("sys: write on closed pipe"); }

// The C++ ABI's handle for this object (crtbegin.o's elsewhere).
void *__dso_handle = &__dso_handle;

// abort (C23 §7.24.4.1): said on stdout, then a trap, a fault that
// the process's fault endpoint hears of, or that ends it.
bool td_stdout_write(const void *bytes, unsigned long n);
bool td_stdout_flush(void);
bool td_stderr_write(const void *bytes, unsigned long n);

// write (POSIX XSH) to stdout (1) and stderr (2): stdout's lines, a stderr
// write at once. Weak:
// a tier 1 program's fdio (system/fdio, M6g) gives the write for every
// descriptor, these two included.
extern int *__errno_location(void);
__attribute__((weak)) long write(int fd, const void *buffer, unsigned long count) {
  if (fd != 1 && fd != 2) {
    *__errno_location() = 9;  // EBADF
    return -1;
  }
  if (count == 0 || !buffer) return 0;
  if (fd == 2 ? td_stderr_write(buffer, count) : td_stdout_write(buffer, count)) return (long)count;
  *__errno_location() = 32;  // EPIPE
  return -1;
}
_Noreturn void abort(void) {
  td_stdout_write("abort()\n", 8);
  td_stdout_flush();
  __builtin_trap();
}

// The compiler's 128-bit shifts by a variable amount (compiler-rt's names
// and ABI): code optimized for size calls them rather than expanding the
// shift (LibC's UInt128 significands, M6d), and tier 0 links no
// compiler-rt. In 64-bit halves, so that they can't become calls to
// themselves.
typedef unsigned long long td_u64;
typedef union {
  unsigned __int128 all;
  struct {
    td_u64 low, high;  // little-endian, as all three machines are
  } s;
} td_u128;

unsigned __int128 __ashlti3(unsigned __int128 a, int b) {
  td_u128 x = {.all = a}, r;
  if (b == 0) return a;
  if (b >= 64) {
    r.s.low = 0;
    r.s.high = x.s.low << (b - 64);
  } else {
    r.s.low = x.s.low << b;
    r.s.high = x.s.high << b | x.s.low >> (64 - b);
  }
  return r.all;
}

unsigned __int128 __lshrti3(unsigned __int128 a, int b) {
  td_u128 x = {.all = a}, r;
  if (b == 0) return a;
  if (b >= 64) {
    r.s.high = 0;
    r.s.low = x.s.high >> (b - 64);
  } else {
    r.s.high = x.s.high >> b;
    r.s.low = x.s.low >> b | x.s.high << (64 - b);
  }
  return r.all;
}

void td_cpuid(uint32_t leaf, uint32_t sub, uint32_t *out) {
#if defined(__x86_64__)
  __asm__ volatile("cpuid" : "=a"(out[0]), "=b"(out[1]), "=c"(out[2]), "=d"(out[3]) : "a"(leaf), "c"(sub));
#else
  out[0] = out[1] = out[2] = out[3] = 0;
  (void)leaf;
  (void)sub;
#endif
}

// getenv (C23 §7.24.4.6) over environ (Start.swift's td_boot_getenv). Weak: a tier 1
// program's fdio gives the getenv that reads its /env (D81).
char *td_boot_getenv(const char *name);
__attribute__((weak)) char *getenv(const char *name) { return td_boot_getenv(name); }
