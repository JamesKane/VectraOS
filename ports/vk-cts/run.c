// SPDX-License-Identifier: BSD-3-Clause
//
// vkcts-run (vk-cts(8), D205): the program that runs a shard of the Vulkan CTS's cases, in C because it only starts
// processes (posix_spawn and waitpid, spawn(2)) and reads a list; the CTS is deqp-vk's, which it starts.
//
//   vkcts-run [-b BATCH] [-t SECONDS] [-s SECONDS] [-w MS] SHARD
//
// SHARD is a list of case names, one a line (/lib/vk-cts/cases/shardNN.txt). The cases run BATCH at a time (25), each
// batch by one deqp-vk, which prints each case's result on the console as the CTS does:
//
//   Test case 'dEQP-VK.api.smoke.triangle'..
//     Pass (Pass)
//
// A batch that ends any way but with the CTS's own two exit codes (0, every case passed or wasn't supported, and 1,
// some failed) did not finish: the CTS ended its run early after a fatal error, such as running out of memory (3,
// patch 0008), or deqp-vk crashed (the process ended by a fault), or hung (it was still running after
// SECONDS, 120, and is killed through /proc/<pid>/ctl). Then each of the batch's cases runs by itself in a deqp-vk of
// its own, under a limit of SECONDS 30 (-s), so that the one that crashed or hung is the one with no result, and the
// others have theirs. The runner says what it does in lines of its own, which tell the report where a process began
// and how it ended:
//
//   vkcts: shard SHARD cases N batch B
//   vkcts: batch I of K (a batch's first case number, its size)
//   vkcts: batch I exit CODE            CODE is the exit code, or killed (hung)
//   vkcts: single I CASE
//   vkcts: single I exit CODE
//   vkcts: shard SHARD done: ...
//
// The report (ports/vk-cts/report.sh) reads the console's lines, those and the CTS's, and takes a case's last result.

#include <errno.h>
#include <fcntl.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

extern char **environ;

#define MAX_CASES 4096
#define MAX_NAME 1024

static char *cases[MAX_CASES];
static int ncases;
static const char *deqp = "/bin/deqp-vk";
static int batch_limit = 120;
static int single_limit = 30;
// -w MS: a pause after each deqp-vk, MS for each console record it is likely to have written (three a case and twenty
// more), so the kernel's debuglog (512 records, overwritten when full) drains to a slow serial console before the next
// process writes: the Orange Pi's 115200 baud carries about a hundred records a second.
static void pause_ms(long ms);
static int record_ms = 0;
static void drain(int cases) {
  if (record_ms > 0) pause_ms((long)(3 * cases + 20) * record_ms);
}
static int spawned_batches, spawned_singles, crashed_batches, killed;

static int release_if_held(pid_t pid);

static long now_ms(void) {
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (long)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

static void pause_ms(long ms) {
  struct timespec ts = {ms / 1000, (ms % 1000) * 1000000};
  nanosleep(&ts, NULL);
}

// run_deqp: deqp-vk on the comma-separated case list, waited for, at most limit seconds. Returns its exit code, or
// -1 for a process that was killed for running over, or -2 for one that didn't start.
static int run_deqp(const char *list, int limit) {
  char *argv[] = {"deqp-vk",
                  "--deqp-archive-dir=/lib/vk-cts",
                  "--deqp-log-filename=-",
                  "--deqp-log-images=disable",
                  "--deqp-log-shader-sources=disable",
                  "--deqp-shadercache=disable",
                  "--deqp-watchdog=disable",
                  "--deqp-crashhandler=disable",
                  "--deqp-visibility=hidden",
                  NULL,
                  NULL};
  char option[32768];
  snprintf(option, sizeof option, "--deqp-case=%s", list);
  argv[9] = option;
  pid_t pid = 0;
  int err = posix_spawn(&pid, deqp, NULL, NULL, argv, environ);
  if (err != 0) {
    printf("vkcts: cannot start %s: error %d\n", deqp, err);
    return -2;
  }
  long deadline = now_ms() + (long)limit * 1000;
  int status = 0;
  int killed_it = 0;
  int ticks = 0;
  for (;;) {
    pid_t done = waitpid(pid, &status, WNOHANG);
    if (done == pid) break;
    if (done < 0 && errno != EINTR) {
      printf("vkcts: waitpid: error %d\n", errno);
      return -2;
    }
    if (!killed_it && now_ms() > deadline) {
      char path[64];
      snprintf(path, sizeof path, "/proc/%d/ctl", (int)pid);
      int fd = open(path, O_WRONLY);
      if (fd >= 0) {
        if (write(fd, "kill\n", 5) < 0) printf("vkcts: kill %d: error %d\n", (int)pid, errno);
        close(fd);
      } else {
        printf("vkcts: cannot open %s: error %d\n", path, errno);
      }
      killed_it = 1;
      killed++;
      deadline = now_ms() + 10000;
    } else if (killed_it && now_ms() > deadline) {
      // It would not die: nothing more to wait for here.
      printf("vkcts: %d would not end\n", (int)pid);
      return -1;
    }
    if (!killed_it && ++ticks % 10 == 0 && release_if_held(pid)) printf("vkcts: %d crashed, released\n", (int)pid);
    pause_ms(20);
  }
  if (killed_it) return -1;
  if (WIFEXITED(status)) return WEXITSTATUS(status);
  return 255;
}

// held_by_crashd: whether crashd (crash(6)) holds pid, from the `held <pid> ...` lines of /crash/status; if so it is
// released at once, so the crash ends the process now rather than after crashd's 30 s hold (the record and backtrace
// are written all the same).
static int release_if_held(pid_t pid) {
  int fd = open("/crash/status", O_RDONLY);
  if (fd < 0) return 0;
  static char text[8192];
  ssize_t n = read(fd, text, sizeof text - 1);
  close(fd);
  if (n <= 0) return 0;
  text[n] = 0;
  char want[32];
  int wl = snprintf(want, sizeof want, "held %d ", (int)pid);
  for (char *p = text; p && *p; p = strchr(p, '\n'), p = p ? p + 1 : NULL) {
    if (strncmp(p, want, (size_t)wl) != 0) continue;
    int c = open("/crash/ctl", O_WRONLY);
    if (c < 0) return 0;
    char cmd[32];
    int cl = snprintf(cmd, sizeof cmd, "release %d\n", (int)pid);
    int ok = write(c, cmd, (size_t)cl) == cl;
    close(c);
    return ok;
  }
  return 0;
}

static void print_exit(const char *what, int index, int code) {
  if (code == -1)
    printf("vkcts: %s %d exit killed\n", what, index);
  else
    printf("vkcts: %s %d exit %d\n", what, index, code);
}

int main(int argc, char **argv) {
  int batch = 25;
  int i = 1;
  for (; i < argc && argv[i][0] == '-'; i++) {
    if (!strcmp(argv[i], "-b") && i + 1 < argc) batch = atoi(argv[++i]);
    else if (!strcmp(argv[i], "-t") && i + 1 < argc) batch_limit = atoi(argv[++i]);
    else if (!strcmp(argv[i], "-s") && i + 1 < argc) single_limit = atoi(argv[++i]);
    else if (!strcmp(argv[i], "-w") && i + 1 < argc) record_ms = atoi(argv[++i]);
    else if (!strcmp(argv[i], "-p") && i + 1 < argc) deqp = argv[++i];
    else {
      fprintf(stderr, "usage: vkcts-run [-b BATCH] [-t SECONDS] [-s SECONDS] [-w MS] SHARD\n");
      return 2;
    }
  }
  if (i >= argc || batch < 1) {
    fprintf(stderr, "usage: vkcts-run [-b BATCH] [-t SECONDS] [-s SECONDS] [-w MS] SHARD\n");
    return 2;
  }
  const char *shard = argv[i];
  FILE *f = fopen(shard, "r");
  if (!f) {
    printf("vkcts: cannot open %s: error %d\n", shard, errno);
    return 1;
  }
  char line[MAX_NAME];
  while (ncases < MAX_CASES && fgets(line, sizeof line, f)) {
    size_t n = strlen(line);
    while (n > 0 && (line[n - 1] == '\n' || line[n - 1] == '\r')) line[--n] = 0;
    if (n == 0) continue;
    cases[ncases++] = strdup(line);
  }
  fclose(f);
  printf("vkcts: shard %s cases %d batch %d\n", shard, ncases, batch);

  static char list[32768];
  for (int first = 0; first < ncases; first += batch) {
    int n = ncases - first < batch ? ncases - first : batch;
    list[0] = 0;
    size_t len = 0;
    for (int k = 0; k < n; k++) {
      size_t l = strlen(cases[first + k]);
      if (len + l + 2 >= sizeof list) { n = k; break; }
      if (k) list[len++] = ',';
      memcpy(list + len, cases[first + k], l + 1);
      len += l;
    }
    printf("vkcts: batch %d of %d\n", first, n);
    spawned_batches++;
    int code = run_deqp(list, batch_limit);
    drain(n);
    print_exit("batch", first, code);
    if (code == 0 || code == 1) continue;
    crashed_batches++;
    for (int k = 0; k < n; k++) {
      printf("vkcts: single %d %s\n", first + k, cases[first + k]);
      spawned_singles++;
      int c = run_deqp(cases[first + k], single_limit);
      drain(1);
      print_exit("single", first + k, c);
    }
  }
  printf("vkcts: shard %s done: %d cases, %d batches, %d unfinished batches, %d single runs, %d killed\n", shard,
         ncases, spawned_batches, crashed_batches, spawned_singles, killed);
  return 0;
}
