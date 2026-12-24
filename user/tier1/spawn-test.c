// spawn-test: posix_spawn and waitpid (FDIO's, D80, spawn(2)). Started with
// the right to start programs (its manifest's `programs`), it starts the
// programs of rc's test (user/test/swift/RcTools.swift) and sees how each
// ended. `spawn-test refused` is one started without it, as rc's programs
// are: posix_spawn must say EPERM, and the program go on. C because it is
// C's interface.

#include <errno.h>
#include <fcntl.h>
#include <spawn.h>
#include <stdio.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

static int failures;

static void check(int ok, const char *what) {
  if (!ok) {
    printf("spawn-test: FAILED: %s\n", what);
    failures++;
  }
}

// Starts `name` (in /bin) with one argument or none, waits for it, and gives its exit
// status; -1 if it couldn't.
static int run(const char *name, const char *argument) {
  char *argv[] = {(char *)name, (char *)argument, NULL};
  pid_t pid = 0;
  int status = -1;
  if (posix_spawnp(&pid, name, NULL, NULL, argv, environ) != 0 || pid <= 0) return -1;
  if (waitpid(pid, &status, 0) != pid || !WIFEXITED(status)) return -1;
  return WEXITSTATUS(status);
}

// Whether the launcher's file `path` holds `first`, and `then` after it.
static int launcher(const char *path, const char *first, const char *then) {
  static char text[65536];
  size_t length = 0;
  int fd = open(path, O_RDONLY);
  if (fd < 0) return 0;
  ssize_t n;
  while (length < sizeof text - 1 && (n = read(fd, text + length, sizeof text - 1 - length)) > 0) length += (size_t)n;
  close(fd);
  text[length] = 0;
  const char *at = strstr(text, first);
  return at && strstr(at, then);
}

static int refused(void) {
  char *argv[] = {"t-code", NULL};
  pid_t pid = 77;
  int status = 77;
  for (int i = 0; i < 2; i++) {
    check(posix_spawn(&pid, "/bin/t-code", NULL, NULL, argv, environ) == EPERM, "posix_spawn: EPERM");
    check(posix_spawnp(&pid, "no-such-program", NULL, NULL, argv, environ) == EPERM, "posix_spawnp: EPERM");
  }
  check(pid == 77, "no pid");
  check(waitpid(-1, &status, 0) == -1 && errno == ECHILD && status == 77, "no child: ECHILD");
  printf(failures ? "spawn-test: FAILED\n" : "spawn-test: refused with EPERM, and goes on\n");
  return failures ? 1 : 0;
}

int main(int argc, char **argv) {
  if (argc > 1 && strcmp(argv[1], "refused") == 0) return refused();
  char *code[] = {"t-code", NULL};
  pid_t pid = 0;
  int status = -1;
  check(posix_spawn(&pid, "/bin/t-code", NULL, NULL, code, environ) == 0 && pid > 0, "posix_spawn");
  check(waitpid(pid, &status, 0) == pid && WIFEXITED(status) && WEXITSTATUS(status) == 3, "waitpid: exited 3");
  check(waitpid(pid, &status, 0) == -1 && errno == ECHILD, "waitpid again: ECHILD");
  check(run("t-cwd", NULL) == 0, "exited 0");
  char *fault[] = {"t-fault", NULL};
  char line[64];
  check(posix_spawnp(&pid, "t-fault", NULL, NULL, fault, environ) == 0 && waitpid(pid, &status, 0) == pid && WEXITSTATUS(status) == 139,
        "a fault: 139");
  snprintf(line, sizeof line, "crash=user pid=%d ", (int)pid);
  check(launcher("/svc/launcher/crash", line, "program=t-fault"), "the launcher has the fault's record, by its pid");
  check(run("t-killed", NULL) == 137, "killed: 137");

  // Its directory and its namespace are the caller's.
  check(run("t-in", "/") == 0, "started in /");
  check(chdir("/bootfs/etc") == 0 && run("t-in", "/bootfs/etc") == 0, "started in the caller's directory");
  check(run("t-has", "/bootfs/etc/rc/stdio") == 0, "it has the caller's namespace");
  check(run("t-has", "/bootfs/etc/rc/none") == 1, "and not more");
  // It may start no programs itself.
  check(run("spawn-test", "refused") == 0, "a child's posix_spawn is refused");
  // From a path in the namespace that isn't /bin's, and one relative to the directory.
  char *in[] = {"t-code", NULL};
  check(chdir("/bootfs/bin") == 0 && posix_spawn(&pid, "t-code", NULL, NULL, in, environ) == 0 &&
            waitpid(pid, &status, 0) == pid && WEXITSTATUS(status) == 3,
        "a program at a path of the namespace");

  // Two at once, one that waits for its reader for good left to the end of
  // this program.
  pid_t first = 0, second = 0;
  char *slow[] = {"t-sleep", NULL};
  check(posix_spawnp(&first, "t-sleep", NULL, NULL, slow, environ) == 0, "a program that goes on");
  check(waitpid(first, &status, WNOHANG) == 0, "WNOHANG: 0 while it does");
  snprintf(line, sizeof line, "process %d ", (int)first);
  check(launcher("/svc/launcher/trace/procs", line, " t-sleep\n"), "the launcher lists it");
  check(posix_spawnp(&second, "t-code", NULL, NULL, code, environ) == 0 && second != first, "two at once");
  check(waitpid(second, &status, 0) == second && WEXITSTATUS(status) == 3, "the second waited for first");

  check(posix_spawn(&pid, "/bin/no-such-program", NULL, NULL, code, environ) == ENOENT, "a missing program: ENOENT");
  check(posix_spawn(&pid, "/bootfs/etc/rc/stdio", NULL, NULL, code, environ) == ENOEXEC, "a script: ENOEXEC");
  check(posix_spawn(&pid, "/bin/link-stale", NULL, NULL, code, environ) != 0, "a program linked against another build of a library: refused");
  posix_spawn_file_actions_t actions;
  posix_spawn_file_actions_init(&actions);
  check(posix_spawn(&pid, "/bin/t-code", &actions, NULL, code, environ) == ENOSYS, "file actions: ENOSYS");
  printf(failures ? "spawn-test: FAILED\n" : "spawn-test: passed\n");
  return failures ? 1 : 0;
}
