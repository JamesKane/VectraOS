// D127's rows, the same program on VectraOS, Linux, FreeBSD and Fuchsia:
// one portable C source built by our bundled clang for each (on the peers
// against a sysroot copied from the board, host-only, D4; Fuchsia's in its
// own tree, fuchsia/BUILD.gn). C because the program must be the same on
// every OS, and the peers run no Swift.
//
//   peer-bench [-c CPU,CPU] [-d DIR] [-b DISK] [-t DIRS] [-l N] [ROW ...]
//
// Each row prints `budget name=peer.<row> value=<v> unit=<u>` lines.
// -c pins the main thread to the first CPU and a partner to the second
// (the OS's numbers for the same two cores, chosen by MPIDR by the
// caller), and nothing runs if it can't (VectraOS and Fuchsia have no call
// for it: the rows run unpinned there); -d is where the file rows make their
// files (cached rows: any file system). With no ROW, every row here
// runs but the 9P rows, which need DIR on a mount, and the disk rows,
// which need -b, a whole disk they only read (below). -t makes tree_walk's
// tree of DIRS directories in place of 100, and -l keeps N threads busy
// beside the rows. Rows not here (the bench drive's, the network's, the loaded
// latency rows, footprint) are run by each OS's harness (README.md).

#define _GNU_SOURCE
#include <errno.h>
#include <dirent.h>
#include <fcntl.h>
#if !defined(__Fuchsia__)
#include <ftw.h>
#endif
#include <pthread.h>
#include <sched.h>
#include <spawn.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>
#if defined(__Fuchsia__)
#include <lib/fdio/spawn.h>
#include <zircon/syscalls.h>
#endif
#if defined(__FreeBSD__)
#include <sys/cpuset.h>
#include <sys/param.h>
#include <pthread_np.h>
#include <sys/syscall.h>
#elif defined(__linux__)
#include <sys/syscall.h>
#endif

extern char **environ;

static int cpu_main = -1, cpu_partner = -1;
static const char *dir = ".";
static const char *disk = NULL;
static int tree_dirs = 100;
static char self_dir[1024] = ".";

static uint64_t now_ns(void) {
  struct timespec t;
  clock_gettime(CLOCK_MONOTONIC, &t);
  return (uint64_t)t.tv_sec * 1000000000u + (uint64_t)t.tv_nsec;
}

static void budget(const char *row, const char *suffix, double value, const char *unit) {
  printf("budget name=peer.%s%s value=%.0f unit=%s\n", row, suffix, value, unit);
  fflush(stdout);
}

static void pin(int cpu) {
  if (cpu < 0) return;
#if defined(__FreeBSD__)
  cpuset_t set;
  CPU_ZERO(&set);
  CPU_SET(cpu, &set);
  if (pthread_setaffinity_np(pthread_self(), sizeof set, &set) != 0) {
    fprintf(stderr, "peer-bench: can't pin to %d\n", cpu);
    exit(2);
  }
#elif defined(__linux__) || defined(__vectraos__)
  cpu_set_t set;
  CPU_ZERO(&set);
  CPU_SET(cpu, &set);
  if (pthread_setaffinity_np(pthread_self(), sizeof set, &set) != 0) {
    fprintf(stderr, "peer-bench: can't pin to %d\n", cpu);
    exit(2);
  }
#else
  // Fuchsia: a thread's CPUs come from a scheduler role, which a program
  // can't set itself.
  fprintf(stderr, "peer-bench: can't pin to %d\n", cpu);
  exit(2);
#endif
}

static int compare_u64(const void *a, const void *b) {
  uint64_t x = *(const uint64_t *)a, y = *(const uint64_t *)b;
  return x < y ? -1 : x > y;
}

static uint64_t percentile(uint64_t *v, size_t n, double p) {
  qsort(v, n, sizeof *v, compare_u64);
  size_t i = (size_t)(p * (double)(n - 1) + 0.5);
  return v[i < n ? i : n - 1];
}

// syscall_null (best column): the cheapest real kernel entry: getppid on
// the peers; on VectraOS, which has no parent ids, getpid, an
// object_get_info its libc doesn't cache (heavier than getppid; the
// syscall.null budget is the null call itself); on Fuchsia, whose getppid
// makes no call, closing the invalid handle (its benchmarks' null call).
static void row_syscall_null(void) {
  enum { N = 10000 };
#if !defined(__vectraos__) && !defined(__Fuchsia__)
  for (int i = 0; i < 1000; i++) (void)getppid();
#endif
  uint64_t t0 = now_ns();
  for (int i = 0; i < N; i++) {
#if defined(__vectraos__)
    (void)getpid();
#elif defined(__Fuchsia__)
    (void)zx_handle_close(ZX_HANDLE_INVALID);
#elif defined(SYS_getppid)
    (void)syscall(SYS_getppid);
#else
    (void)getppid();
#endif
  }
  budget("syscall_null", "", (double)(now_ns() - t0) / N, "ns");
}

// ipc_rtt_same, ipc_rtt_cross (same column): a byte each way over two
// pipes between two threads, on one core and across two; median of 10k.
struct pingpong {
  int to[2], from[2];
  int cpu;
};

static void *pong(void *arg) {
  struct pingpong *p = arg;
  pin(p->cpu);
  char c;
  while (read(p->to[0], &c, 1) == 1) {
    if (c == 'q') break;
    if (write(p->from[1], &c, 1) != 1) break;
  }
  return NULL;
}

static void ipc_rtt(const char *row, int partner) {
  enum { N = 10000, WARM = 1000 };
  struct pingpong p = {.cpu = partner};
  if (pipe(p.to) != 0 || pipe(p.from) != 0) return;
  pthread_t t;
  pthread_create(&t, NULL, pong, &p);
  static uint64_t lat[N];
  char c = 'x';
  for (int i = 0; i < N + WARM; i++) {
    uint64_t t0 = now_ns();
    if (write(p.to[1], &c, 1) != 1 || read(p.from[0], &c, 1) != 1) break;
    if (i >= WARM) lat[i - WARM] = now_ns() - t0;
  }
  c = 'q';
  (void)write(p.to[1], &c, 1);
  pthread_join(t, NULL);
  close(p.to[0]), close(p.to[1]), close(p.from[0]), close(p.from[1]);
  budget(row, "", (double)percentile(lat, N, 0.5), "ns");
}

static void row_ipc_rtt_same(void) { ipc_rtt("ipc_rtt_same", cpu_main); }
static void row_ipc_rtt_cross(void) { ipc_rtt("ipc_rtt_cross", cpu_partner); }

// wake_cross: a waiter on the partner core woken through a condition
// variable; from the signal to the waiter running; median and p99 of 2k.
static pthread_mutex_t wake_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t wake_cond = PTHREAD_COND_INITIALIZER;
static uint64_t wake_sent;
static int wake_round = 0, wake_seen = 0, wake_stop = 0;
static _Atomic int waiter_ready = 0;
enum { WAKES = 2000 };
static uint64_t wake_lat[WAKES];

static void *waiter(void *arg) {
  (void)arg;
  pin(cpu_partner);
  pthread_mutex_lock(&wake_lock);
  for (;;) {
    atomic_store(&waiter_ready, 1);
    while (wake_round == wake_seen && !wake_stop) pthread_cond_wait(&wake_cond, &wake_lock);
    if (wake_stop) break;
    uint64_t t = now_ns();
    if (wake_seen < WAKES) wake_lat[wake_seen] = t - wake_sent;
    wake_seen = wake_round;
  }
  pthread_mutex_unlock(&wake_lock);
  return NULL;
}

static void row_wake_cross(void) {
  pthread_t t;
  pthread_create(&t, NULL, waiter, NULL);
  for (int i = 0; i < WAKES; i++) {
    // The waiter asleep in its wait before the next signal.
    while (!atomic_load(&waiter_ready)) sched_yield();
    struct timespec pause = {0, 200000};
    nanosleep(&pause, NULL);
    pthread_mutex_lock(&wake_lock);
    atomic_store(&waiter_ready, 0);
    wake_sent = now_ns();
    wake_round = i + 1;
    pthread_cond_signal(&wake_cond);
    pthread_mutex_unlock(&wake_lock);
  }
  while (!atomic_load(&waiter_ready)) sched_yield();
  pthread_mutex_lock(&wake_lock);
  wake_stop = 1;
  pthread_cond_signal(&wake_cond);
  pthread_mutex_unlock(&wake_lock);
  pthread_join(t, NULL);
  budget("wake_cross", ".p50", (double)percentile(wake_lat, WAKES, 0.5), "ns");
  budget("wake_cross", ".p99", (double)percentile(wake_lat, WAKES, 0.99), "ns");
}

// fault_anon: touch a fresh 64 MiB anonymous mapping; ns per page.
static void row_fault_anon(void) {
  size_t size = 64u << 20, page = (size_t)sysconf(_SC_PAGESIZE);
  char *p = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
  if (p == MAP_FAILED) return;
  uint64_t t0 = now_ns();
  for (size_t i = 0; i < size; i += page) p[i] = 1;
  uint64_t t = now_ns() - t0;
  munmap(p, size);
  budget("fault_anon", "", (double)t / (double)(size / page), "ns");
}

// map_unmap: map and unmap 4 KiB and 2 MiB, 10k each; mean.
static void map_unmap(const char *suffix, size_t size) {
  enum { N = 10000 };
  uint64_t t0 = now_ns();
  for (int i = 0; i < N; i++) {
    void *p = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    if (p == MAP_FAILED) return;
    munmap(p, size);
  }
  budget("map_unmap", suffix, (double)(now_ns() - t0) / N, "ns");
}

static void row_map_unmap(void) {
  map_unmap(".4k", 4096);
  map_unmap(".2m", 2u << 20);
}

// spawn_exit_static, spawn_exit_linked: posix_spawn of hello until
// waitpid returns; median of 200. On Fuchsia, fdio_spawn until the
// process has ended (it has no posix_spawn).
static void spawn_exit(const char *row, const char *program) {
  enum { N = 200 };
  static uint64_t lat[N];
  char path[1100];
  snprintf(path, sizeof path, "%s/%s", self_dir, program);
  char *argv[] = {path, NULL};
  for (int i = 0; i < N + 10; i++) {
    uint64_t t0 = now_ns();
#if defined(__Fuchsia__)
    zx_handle_t process;
    if (fdio_spawn(ZX_HANDLE_INVALID, FDIO_SPAWN_CLONE_ALL, path, (const char *const *)argv, &process) != ZX_OK) {
      fprintf(stderr, "peer-bench: can't spawn %s\n", path);
      return;
    }
    (void)zx_object_wait_one(process, ZX_TASK_TERMINATED, ZX_TIME_INFINITE, NULL);
    zx_handle_close(process);
#else
    pid_t pid;
    if (posix_spawn(&pid, path, NULL, NULL, argv, environ) != 0) {
      fprintf(stderr, "peer-bench: can't spawn %s\n", path);
      return;
    }
    int status;
    waitpid(pid, &status, 0);
#endif
    if (i >= 10) lat[i - 10] = now_ns() - t0;
  }
  budget(row, "", (double)percentile(lat, N, 0.5), "ns");
}

// Fuchsia links no program statically: no row.
static void row_spawn_exit_static(void) {
#if !defined(__Fuchsia__)
  spawn_exit("spawn_exit_static", "hello-static");
#endif
}
static void row_spawn_exit_linked(void) { spawn_exit("spawn_exit_linked", "hello-linked"); }

// thread_create: create and join a thread, 1k; mean.
static void *nothing(void *arg) { return arg; }

static void row_thread_create(void) {
  enum { N = 1000 };
  uint64_t t0 = now_ns();
  for (int i = 0; i < N; i++) {
    pthread_t t;
    pthread_create(&t, NULL, nothing, NULL);
    pthread_join(t, NULL);
  }
  budget("thread_create", "", (double)(now_ns() - t0) / N, "ns");
}

// clock_mono: clock_gettime(CLOCK_MONOTONIC), 1M; mean.
static void row_clock_mono(void) {
  enum { N = 1000000 };
  struct timespec t;
  uint64_t t0 = now_ns();
  for (int i = 0; i < N; i++) clock_gettime(CLOCK_MONOTONIC, &t);
  budget("clock_mono", "", (double)(now_ns() - t0) / N, "ns");
}

// cpu_mhz: the clock the row's core ran at, from a chain of 200M
// dependent adds (one a cycle on every core here): every other row is
// read against it.
static void row_cpu_mhz(void) {
  enum { N = 200000000 };
  uint64_t x = 0;
  uint64_t t0 = now_ns();
#if defined(__x86_64__)
  for (int i = 0; i < N; i++) __asm__ volatile("addq $1, %0" : "+r"(x));
#elif defined(__riscv)
  for (int i = 0; i < N; i++) __asm__ volatile("addi %0, %0, 1" : "+r"(x));
#else
  for (int i = 0; i < N; i++) __asm__ volatile("add %0, %0, #1" : "+r"(x));
#endif
  budget("cpu_mhz", "", (double)N * 1000.0 / (double)(now_ns() - t0), "MHz");
}

// small_read: open, read and close a 64-byte file, 10k (cached); mean.
static void row_small_read(void) {
  enum { N = 10000 };
  char path[1100], buf[128];
  snprintf(path, sizeof path, "%s/peer-small", dir);
  int fd = open(path, O_CREAT | O_TRUNC | O_WRONLY, 0644);
  if (fd < 0) return;
  memset(buf, 'a', 64);
  (void)write(fd, buf, 64);
  close(fd);
  for (int i = 0; i < 100; i++) {
    fd = open(path, O_RDONLY);
    (void)read(fd, buf, sizeof buf);
    close(fd);
  }
  uint64_t t0 = now_ns();
  for (int i = 0; i < N; i++) {
    fd = open(path, O_RDONLY);
    (void)read(fd, buf, sizeof buf);
    close(fd);
  }
  budget("small_read", "", (double)(now_ns() - t0) / N, "ns");
  unlink(path);
}

// small_read_parts: where small_read's time goes: its open, its read and
// its close each timed, 10k; medians.
static void row_small_read_parts(void) {
  enum { N = 10000, WARM = 100 };
  static uint64_t t[3][N];
  static const char *const part[3] = {".open", ".read", ".close"};
  char path[1100], buf[128];
  snprintf(path, sizeof path, "%s/peer-parts", dir);
  int fd = open(path, O_CREAT | O_TRUNC | O_WRONLY, 0644);
  if (fd < 0) return;
  memset(buf, 'a', 64);
  (void)write(fd, buf, 64);
  close(fd);
  for (int i = 0; i < N + WARM; i++) {
    uint64_t a = now_ns();
    fd = open(path, O_RDONLY);
    uint64_t b = now_ns();
    (void)read(fd, buf, sizeof buf);
    uint64_t c = now_ns();
    close(fd);
    uint64_t d = now_ns();
    if (i >= WARM) t[0][i - WARM] = b - a, t[1][i - WARM] = c - b, t[2][i - WARM] = d - c;
  }
  for (int k = 0; k < 3; k++) budget("small_read_parts", part[k], (double)percentile(t[k], N, 0.5), "ns");
  unlink(path);
}

// read_4k: pread of 4 KiB from a cached 1 MiB file, 100k at offsets
// through it; mean.
static void row_read_4k(void) {
  enum { N = 100000, SIZE = 1 << 20 };
  char path[1100];
  static char buf[SIZE];
  snprintf(path, sizeof path, "%s/peer-4k", dir);
  int fd = open(path, O_CREAT | O_TRUNC | O_RDWR, 0644);
  if (fd < 0) return;
  memset(buf, 'b', SIZE);
  (void)write(fd, buf, SIZE);
  for (int i = 0; i < SIZE / 4096; i++) (void)pread(fd, buf, 4096, (off_t)i * 4096);
  uint64_t t0 = now_ns();
  for (int i = 0; i < N; i++) (void)pread(fd, buf, 4096, (off_t)(i % (SIZE / 4096)) * 4096);
  budget("read_4k", "", (double)(now_ns() - t0) / N, "ns");
  close(fd);
  unlink(path);
}

// tree_walk: nftw with stat over 100k entries (cached): 100 directories
// of 1000 empty files, made once and kept in DIR/peer-tree; ns per entry.
static long walked;
#if defined(__Fuchsia__)
// Fuchsia's libc has no nftw: the same walk by hand, each entry statted
// without following links (FTW_PHYS), the root counted as nftw counts it.
static void walk_tree(int at, const char *name) {
  struct stat s;
  if (fstatat(at, name, &s, AT_SYMLINK_NOFOLLOW) != 0) return;
  walked++;
  if (!S_ISDIR(s.st_mode)) return;
  int fd = openat(at, name, O_RDONLY | O_DIRECTORY);
  if (fd < 0) return;
  DIR *d = fdopendir(fd);
  if (d == NULL) {
    close(fd);
    return;
  }
  for (struct dirent *e; (e = readdir(d)) != NULL;) {
    if (strcmp(e->d_name, ".") != 0 && strcmp(e->d_name, "..") != 0) walk_tree(dirfd(d), e->d_name);
  }
  closedir(d);
}
#else
static int count_entry(const char *path, const struct stat *s, int type, struct FTW *f) {
  (void)path, (void)s, (void)type, (void)f;
  walked++;
  return 0;
}
#endif

static void row_tree_walk(void) {
  char root[1100], path[1200];
  snprintf(root, sizeof root, "%s/peer-tree", dir);
  struct stat s;
  if (stat(root, &s) != 0) {
    mkdir(root, 0755);
    for (int d = 0; d < tree_dirs; d++) {
      snprintf(path, sizeof path, "%s/d%03d", root, d);
      mkdir(path, 0755);
      for (int f = 0; f < 1000; f++) {
        snprintf(path, sizeof path, "%s/d%03d/f%04d", root, d, f);
        int fd = open(path, O_CREAT | O_WRONLY, 0644);
        if (fd >= 0) close(fd);
      }
    }
  }
  walked = 0;
#if defined(__Fuchsia__)
  walk_tree(AT_FDCWD, root);  // warms the caches
  walked = 0;
  uint64_t t0 = now_ns();
  walk_tree(AT_FDCWD, root);
#else
  nftw(root, count_entry, 64, FTW_PHYS);  // warms the caches
  walked = 0;
  uint64_t t0 = now_ns();
  nftw(root, count_entry, 64, FTW_PHYS);
#endif
  uint64_t t = now_ns() - t0;
  if (walked > 0) budget("tree_walk", "", (double)t / (double)walked, "ns");
}

// timer_wake_idle: a thread woken every 1 ms for 60 s by an absolute
// sleep; wake error p50, p99 and p99.9 (cyclictest's shape). Fuchsia's
// clock_nanosleep says ENOSYS: its own absolute sleep, zx_nanosleep, on
// the clock CLOCK_MONOTONIC reads.
static void row_timer_wake_idle(void) {
  enum { N = 60000 };
  static uint64_t err[N];
  struct timespec next;
  clock_gettime(CLOCK_MONOTONIC, &next);
  for (int i = 0; i < N; i++) {
    next.tv_nsec += 1000000;
    if (next.tv_nsec >= 1000000000) next.tv_nsec -= 1000000000, next.tv_sec++;
#if defined(__Fuchsia__)
    (void)zx_nanosleep((zx_instant_mono_t)next.tv_sec * 1000000000 + next.tv_nsec);
#else
    while (clock_nanosleep(CLOCK_MONOTONIC, TIMER_ABSTIME, &next, NULL) == EINTR) {}
#endif
    uint64_t woke = now_ns(), due = (uint64_t)next.tv_sec * 1000000000u + (uint64_t)next.tv_nsec;
    err[i] = woke > due ? woke - due : 0;
  }
  budget("timer_wake_idle", ".p50", (double)percentile(err, N, 0.5), "ns");
  budget("timer_wake_idle", ".p99", (double)percentile(err, N, 0.99), "ns");
  budget("timer_wake_idle", ".p999", (double)percentile(err, N, 0.999), "ns");
}

// The 9P rows, run with DIR on a mount of another machine's files (a
// VectraOS node's 9gate import or cpu session's /mnt/term, Linux's v9fs
// or NFS), which holds the files the harness made there beforehand, so
// neither row times making them: DIR/peer-remote (at least 1 MiB) and
// DIR/peer-bulk (any size).
//
// remote_read_4k: pread of 4 KiB at offsets through peer-remote, each
// timed, 2000 after 100 to warm the path; p50 and p99. Over a mount that
// caches, it measures the cache: mount without one.
static void row_remote_read_4k(void) {
  enum { N = 2000, WARM = 100 };
  static uint64_t t[N];
  static char buf[4096];
  char path[1100];
  snprintf(path, sizeof path, "%s/peer-remote", dir);
  int fd = open(path, O_RDONLY);
  struct stat s;
  if (fd < 0 || fstat(fd, &s) != 0 || s.st_size < (1 << 20)) {
    fprintf(stderr, "peer-bench: remote_read_4k needs %s, 1 MiB or more\n", path);
    if (fd >= 0) close(fd);
    return;
  }
  int blocks = (int)(s.st_size / 4096);
  for (int i = 0; i < WARM; i++) (void)pread(fd, buf, 4096, (off_t)(i % blocks) * 4096);
  for (int i = 0; i < N; i++) {
    uint64_t t0 = now_ns();
    if (pread(fd, buf, 4096, (off_t)(i % blocks) * 4096) != 4096) {
      fprintf(stderr, "peer-bench: remote_read_4k: a short read\n");
      close(fd);
      return;
    }
    t[i] = now_ns() - t0;
  }
  close(fd);
  budget("remote_read_4k", ".p50", (double)percentile(t, N, 0.5), "ns");
  budget("remote_read_4k", ".p99", (double)percentile(t, N, 0.99), "ns");
}

// remote_bulk: peer-bulk read from its start to its end in 1 MiB reads,
// once; bytes a second.
static void row_remote_bulk(void) {
  enum { CHUNK = 1 << 20 };
  static char buf[CHUNK];
  char path[1100];
  snprintf(path, sizeof path, "%s/peer-bulk", dir);
  int fd = open(path, O_RDONLY);
  if (fd < 0) {
    fprintf(stderr, "peer-bench: remote_bulk needs %s\n", path);
    return;
  }
  uint64_t total = 0, t0 = now_ns();
  for (;;) {
    ssize_t n = read(fd, buf, CHUNK);
    if (n <= 0) break;
    total += (uint64_t)n;
  }
  uint64_t t = now_ns() - t0;
  close(fd);
  if (total > 0 && t > 0) {
    budget("remote_bulk", ".bytes", (double)total, "B");
    budget("remote_bulk", "", (double)total * 1e9 / (double)t, "B/s");
  }
}

// The disk rows, run with -b on a disk's own file or device, opened to
// read and never written.
//
// disk_read_4k: 4 KiB at scattered offsets in the disk's first 4 GiB, one
// at a time, 5000 after 100; p50 and p99. The offsets are the same in
// every run, and none is read twice.
static int open_disk(void) {
  int fd = disk ? open(disk, O_RDONLY) : -1;
  if (fd < 0) fprintf(stderr, "peer-bench: no disk to read (-b)\n");
  return fd;
}

static void row_disk_read_4k(void) {
  enum { N = 5000, WARM = 100, BLOCKS = 1 << 20 };
  static uint64_t t[N];
  static _Alignas(4096) char buf[4096];
  int fd = open_disk();
  if (fd < 0) return;
  for (int i = 0; i < N + WARM; i++) {
    // An odd multiplier walks every block of a power of two once.
    off_t at = (off_t)(((uint64_t)i * 654321u) % BLOCKS) * 4096;
    uint64_t t0 = now_ns();
    if (pread(fd, buf, 4096, at) != 4096) {
      fprintf(stderr, "peer-bench: disk_read_4k: a short read\n");
      close(fd);
      return;
    }
    if (i >= WARM) t[i - WARM] = now_ns() - t0;
  }
  close(fd);
  budget("disk_read_4k", ".p50", (double)percentile(t, N, 0.5), "ns");
  budget("disk_read_4k", ".p99", (double)percentile(t, N, 0.99), "ns");
}

// disk_read_1m: 512 MiB from the disk's start in 1 MiB reads; bytes a second.
static void row_disk_read_1m(void) {
  enum { CHUNK = 1 << 20, N = 512 };
  static _Alignas(4096) char buf[CHUNK];
  int fd = open_disk();
  if (fd < 0) return;
  uint64_t total = 0, t0 = now_ns();
  for (int i = 0; i < N; i++) {
    ssize_t n = pread(fd, buf, CHUNK, (off_t)i * CHUNK);
    if (n <= 0) break;
    total += (uint64_t)n;
  }
  uint64_t t = now_ns() - t0;
  close(fd);
  if (total > 0) budget("disk_read_1m", "", (double)total * 1e9 / (double)t, "B/s");
}

// -l N: N threads that only count, so as many cores are busy while the
// rows run. They end with the program.
static void *busy(void *arg) {
  volatile uint64_t n = 0;
  (void)arg;
  for (;;) n++;
  return NULL;
}

// save_wait: how long an ordinary thread is kept off its core while a file
// is saved. As many threads as there are cores read the clock without end;
// a step of over 100 us between two readings is time one of them didn't
// run. First for two seconds with nothing else to do (`quiet`: what an
// interrupt or another program takes), then while SAVE_MIB MiB are written
// and synced and SAVE_FILES small files made and synced (`saving`). `worst` is
// the longest step of any thread, `p99` that of all their steps over 100
// us, `lost` the share of the threads' time (parts in 10^6).
#define SAVE_MIB 256
#define SAVE_FILES 100
#define SAVE_STEPS 4096
static struct saver {
  uint64_t steps[SAVE_STEPS], worst, lost;
  _Atomic uint32_t count;
} *savers;
static _Atomic int save_phase = 0;  // 0: not counted, 1: counted, 2: end

static void nap(long ms) {
  struct timespec t = {ms / 1000, ms % 1000 * 1000000};
  nanosleep(&t, NULL);
}

static void *saver(void *arg) {
  struct saver *s = arg;
  uint64_t last = now_ns();
  int phase;
  while ((phase = atomic_load_explicit(&save_phase, memory_order_relaxed)) != 2) {
    uint64_t t = now_ns(), step = t - last;
    last = t;
    if (phase == 0 || step < 100000) continue;
    uint32_t n = atomic_load_explicit(&s->count, memory_order_relaxed);
    if (n < SAVE_STEPS) s->steps[n] = step;
    atomic_store_explicit(&s->count, n + 1, memory_order_relaxed);
    if (step > s->worst) s->worst = step;
    s->lost += step;
  }
  return NULL;
}

static void save_report(const char *suffix, long threads, uint64_t elapsed) {
  static uint64_t all[64 * SAVE_STEPS];
  char name[48];
  size_t n = 0;
  uint64_t worst = 0, lost = 0;
  for (long i = 0; i < threads; i++) {
    uint32_t c = atomic_load(&savers[i].count);
    for (uint32_t k = 0; k < c && k < SAVE_STEPS; k++) all[n++] = savers[i].steps[k];
    if (savers[i].worst > worst) worst = savers[i].worst;
    lost += savers[i].lost;
    atomic_store(&savers[i].count, 0);
    savers[i].worst = savers[i].lost = 0;
  }
  snprintf(name, sizeof name, ".%s.worst", suffix);
  budget("save_wait", name, (double)worst, "ns");
  snprintf(name, sizeof name, ".%s.p99", suffix);
  budget("save_wait", name, n > 0 ? (double)percentile(all, n, 0.99) : 0, "ns");
  snprintf(name, sizeof name, ".%s.lost", suffix);
  budget("save_wait", name, (double)lost * 1e6 / ((double)elapsed * (double)threads), "ppm");
}

static void save(long threads) {
  if (threads > 64) threads = 64;
  savers = calloc((size_t)threads + 1, sizeof *savers);
  char *buf = malloc(1 << 20);
  if (!savers || !buf) return;
  memset(buf, 0x5a, 1 << 20);
  pthread_t ids[64];
  for (long i = 0; i < threads; i++)
    if (pthread_create(&ids[i], NULL, saver, &savers[i]) != 0) exit(2);
  nap(1000);
  uint64_t t0 = now_ns();
  atomic_store(&save_phase, 1);
  nap(2000);
  atomic_store(&save_phase, 0);
  uint64_t quiet = now_ns() - t0;
  nap(50);  // each has seen it
  if (threads > 0) save_report("quiet", threads, quiet);

  char path[1024];
  int failed = 0;
  t0 = now_ns();
  atomic_store(&save_phase, 1);
  snprintf(path, sizeof path, "%s/save.bin", dir);
  int fd = open(path, O_CREAT | O_TRUNC | O_WRONLY, 0644);
  for (int i = 0; fd >= 0 && i < SAVE_MIB; i++) failed |= write(fd, buf, 1 << 20) != 1 << 20;
  failed |= fd < 0 || fsync(fd) != 0;
  if (fd >= 0) close(fd);
  uint64_t big = now_ns() - t0;
  for (int i = 0; i < SAVE_FILES; i++) {
    snprintf(path, sizeof path, "%s/save.%d", dir, i);
    fd = open(path, O_CREAT | O_TRUNC | O_WRONLY, 0644);
    failed |= fd < 0 || write(fd, buf, 4096) != 4096;
    if (i == SAVE_FILES - 1) failed |= fd < 0 || fsync(fd) != 0;
    if (fd >= 0) close(fd);
  }
  uint64_t saving = now_ns() - t0;
  // The small saves again, each call timed: the file made, 4 KiB written, the file closed;
  // then a stat of it, and it opened again to write.
  uint64_t part[5] = {0}, miss = 0;
  static const char *const parts[] = {".create", ".write", ".close", ".stat", ".reopen"};
  for (int i = 0; i < SAVE_FILES; i++) {
    struct stat st;
    snprintf(path, sizeof path, "%s/part.%d", dir, i);
    uint64_t m = now_ns();
    failed |= open(path, O_WRONLY) >= 0;  // what a create does first: it isn't there
    miss += now_ns() - m;
    uint64_t a = now_ns();
    fd = open(path, O_CREAT | O_TRUNC | O_WRONLY, 0644);
    uint64_t b = now_ns();
    failed |= fd < 0 || write(fd, buf, 4096) != 4096;
    uint64_t c = now_ns();
    if (fd >= 0) close(fd);
    uint64_t d = now_ns();
    failed |= stat(path, &st) != 0;
    uint64_t e = now_ns();
    fd = open(path, O_WRONLY);
    uint64_t f = now_ns();
    failed |= fd < 0;
    if (fd >= 0) close(fd);
    part[0] += b - a, part[1] += c - b, part[2] += d - c, part[3] += e - d, part[4] += f - e;
  }
  atomic_store(&save_phase, 0);
  nap(50);
  if (threads > 0) save_report("saving", threads, saving);
  budget(threads > 0 ? "save_wait" : "save_alone", ".big_save", (double)big, "ns");
  budget(threads > 0 ? "save_wait" : "save_alone", ".small_saves", (double)(saving - big), "ns");
  budget(threads > 0 ? "save_wait" : "save_alone", ".miss", (double)miss / SAVE_FILES, "ns");
  for (int k = 0; k < 5; k++) budget(threads > 0 ? "save_wait" : "save_alone", parts[k], (double)part[k] / SAVE_FILES, "ns");
  atomic_store(&save_phase, 2);
  for (long i = 0; i < threads; i++) pthread_join(ids[i], NULL);
  snprintf(path, sizeof path, "%s/save.bin", dir);
  unlink(path);
  for (int i = 0; i < SAVE_FILES; i++) {
    snprintf(path, sizeof path, "%s/save.%d", dir, i);
    unlink(path);
    snprintf(path, sizeof path, "%s/part.%d", dir, i);
    unlink(path);
  }
  if (failed) printf("peer-bench: a save's write FAILED\n");
  free(buf);
  free(savers);
}
static void row_save_wait(void) {
  long threads = sysconf(_SC_NPROCESSORS_ONLN);
  save(threads < 1 ? 1 : threads);
}
// save_alone: the same saves with nothing else running.
static void row_save_alone(void) { save(0); }

static const struct {
  const char *name;
  void (*run)(void);
} rows[] = {
    {"syscall_null", row_syscall_null},
    {"ipc_rtt_same", row_ipc_rtt_same},
    {"ipc_rtt_cross", row_ipc_rtt_cross},
    {"wake_cross", row_wake_cross},
    {"fault_anon", row_fault_anon},
    {"map_unmap", row_map_unmap},
    {"spawn_exit_static", row_spawn_exit_static},
    {"spawn_exit_linked", row_spawn_exit_linked},
    {"thread_create", row_thread_create},
    {"clock_mono", row_clock_mono},
    {"cpu_mhz", row_cpu_mhz},
    {"small_read", row_small_read},
    {"small_read_parts", row_small_read_parts},
    {"read_4k", row_read_4k},
    {"tree_walk", row_tree_walk},
    {"timer_wake_idle", row_timer_wake_idle},
    {"remote_read_4k", row_remote_read_4k},
    {"remote_bulk", row_remote_bulk},
    {"disk_read_4k", row_disk_read_4k},
    {"disk_read_1m", row_disk_read_1m},
    {"save_wait", row_save_wait},
    {"save_alone", row_save_alone},
};

int main(int argc, char **argv) {
  int i = 1;
  for (; i < argc && argv[i][0] == '-'; i++) {
    if (strcmp(argv[i], "-c") == 0 && i + 1 < argc) {
      char *end;
      cpu_main = (int)strtol(argv[++i], &end, 10);
      if (*end != ',') return 2;
      cpu_partner = (int)strtol(end + 1, &end, 10);
      if (*end != 0) return 2;
    } else if (strcmp(argv[i], "-d") == 0 && i + 1 < argc) {
      dir = argv[++i];
    } else if (strcmp(argv[i], "-b") == 0 && i + 1 < argc) {
      disk = argv[++i];
    } else if (strcmp(argv[i], "-t") == 0 && i + 1 < argc) {
      tree_dirs = atoi(argv[++i]);
    } else if (strcmp(argv[i], "-l") == 0 && i + 1 < argc) {
      for (int n = atoi(argv[++i]); n > 0; n--) {
        pthread_t t;
        if (pthread_create(&t, NULL, busy, NULL) != 0) return 2;
      }
    } else {
      fprintf(stderr, "usage: peer-bench [-c CPU,CPU] [-d DIR] [-b DISK] [-t DIRS] [-l N] [ROW ...]\n");
      return 2;
    }
  }
  // hello-static and hello-linked sit beside this program.
  snprintf(self_dir, sizeof self_dir, "%s", argv[0]);
  char *slash = strrchr(self_dir, '/');
  // Without a directory: the working one, or /bin on VectraOS, where the
  // launcher starts a program by its name, or the package's on Fuchsia.
#if defined(__vectraos__)
  if (slash) *slash = 0; else snprintf(self_dir, sizeof self_dir, "/bin");
#elif defined(__Fuchsia__)
  if (slash) *slash = 0; else snprintf(self_dir, sizeof self_dir, "/pkg/bin");
#else
  if (slash) *slash = 0; else snprintf(self_dir, sizeof self_dir, ".");
#endif
  pin(cpu_main);
  int ran = 0;
  for (size_t r = 0; r < sizeof rows / sizeof rows[0]; r++) {
    // The 9P rows, the disk's and the saves run only when named: they need a mount and its files, a disk, or 300 MB of room.
    int wanted = i == argc && strncmp(rows[r].name, "remote_", 7) != 0 && strncmp(rows[r].name, "disk_", 5) != 0 && strncmp(rows[r].name, "save_", 5) != 0;
    for (int a = i; a < argc; a++) wanted |= strcmp(argv[a], rows[r].name) == 0;
    if (wanted) rows[r].run(), ran++;
  }
  return ran > 0 ? 0 : 2;
}
