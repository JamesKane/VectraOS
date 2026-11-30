// SPDX-License-Identifier: BSD-3-Clause
//
// vk-cts compat (vk-cts(8)): what the CTS's delibs call that the libc doesn't have, in C because they are C's names
// and the libc's interface is (the headers beside this file say what each is for). Linked into deqp-vk with the
// port's objects. A call that has no meaning here (signals, a process's descriptors' flags, another CPU affinity)
// returns the failure its header gives; the arithmetic is the textbook's over the libc's exp, log and sqrt, exact
// enough for the CTS's own reference values (which it checks with tolerances) and no more.

#include <errno.h>
#include <fcntl.h>
#include <malloc.h>
#include <math.h>
#include <signal.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/syscall.h>
#include <fenv.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

sighandler_t signal(int number, sighandler_t handler) {
  (void)number;
  (void)handler;
  errno = ENOSYS;
  return SIG_ERR;
}

int sigaction(int number, const struct sigaction *action, struct sigaction *old) {
  (void)number;
  (void)action;
  (void)old;
  errno = ENOSYS;
  return -1;
}

int sigemptyset(sigset_t *set) {
  *set = 0;
  return 0;
}

int raise(int number) {
  (void)number;
  errno = ENOSYS;
  return -1;
}

long syscall(long number, ...) {
  (void)number;
  errno = ENOSYS;
  return -1;
}

int fcntl(int fd, int cmd, ...) {
  (void)fd;
  (void)cmd;
  errno = ENOSYS;
  return -1;
}

static int rounding_mode = FE_TONEAREST;
int fegetround(void) { return rounding_mode; }
int fesetround(int mode) {
  rounding_mode = mode;
  return 0;
}

void __assert_fail(const char *expression, const char *file, unsigned int line, const char *function) {
  fprintf(stderr, "Assertion '%s' failed at %s:%u (%s)\n", expression, file, line, function);
  abort();
}

int usleep(useconds_t microseconds) {
  struct timespec ts = {(time_t)(microseconds / 1000000), (long)(microseconds % 1000000) * 1000};
  return nanosleep(&ts, 0);
}

unsigned int sleep(unsigned int seconds) {
  struct timespec ts = {(time_t)seconds, 0};
  nanosleep(&ts, 0);
  return 0;
}

// Descriptors can't be passed between processes (sys/socket.h): each call says so.
int socket(int domain, int type, int protocol) {
  (void)domain, (void)type, (void)protocol;
  errno = ENOSYS;
  return -1;
}
int socketpair(int domain, int type, int protocol, int fds[2]) {
  (void)domain, (void)type, (void)protocol, (void)fds;
  errno = ENOSYS;
  return -1;
}
ssize_t send(int fd, const void *buffer, size_t length, int flags) {
  (void)fd, (void)buffer, (void)length, (void)flags;
  errno = ENOSYS;
  return -1;
}
ssize_t recv(int fd, void *buffer, size_t length, int flags) {
  (void)fd, (void)buffer, (void)length, (void)flags;
  errno = ENOSYS;
  return -1;
}
ssize_t sendmsg(int fd, const struct msghdr *message, int flags) {
  (void)fd, (void)message, (void)flags;
  errno = ENOSYS;
  return -1;
}
ssize_t recvmsg(int fd, struct msghdr *message, int flags) {
  (void)fd, (void)message, (void)flags;
  errno = ENOSYS;
  return -1;
}

int dup(int fd) {
  (void)fd;
  errno = ENOSYS;
  return -1;
}

int dup2(int fd, int to) {
  (void)fd, (void)to;
  errno = ENOSYS;
  return -1;
}

double sinh(double x) {
  if (fabs(x) < 1e-5) return x;
  return (exp(x) - exp(-x)) / 2;
}
double cosh(double x) { return (exp(x) + exp(-x)) / 2; }
double tanh(double x) {
  if (fabs(x) < 1e-5) return x;
  if (x > 20) return 1;
  if (x < -20) return -1;
  double e = exp(2 * x);
  return (e - 1) / (e + 1);
}
double asinh(double x) {
  double a = fabs(x);
  double r = log(a + sqrt(a * a + 1));
  return x < 0 ? -r : r;
}
double acosh(double x) { return log(x + sqrt(x * x - 1)); }
double atanh(double x) { return log((1 + x) / (1 - x)) / 2; }
double expm1(double x) {
  if (fabs(x) < 1e-5) return x + x * x / 2;
  return exp(x) - 1;
}
double log1p(double x) {
  double u = 1 + x;
  if (u == 1) return x;
  return log(u) * x / (u - 1);
}
double cbrt(double x) {
  if (x == 0) return x;
  double a = fabs(x);
  double r = exp(log(a) / 3);
  r = r - (r * r * r - a) / (3 * r * r);
  return x < 0 ? -r : r;
}
double hypot(double x, double y) {
  double a = fabs(x), b = fabs(y);
  if (a < b) {
    double t = a;
    a = b;
    b = t;
  }
  if (a == 0) return 0;
  double q = b / a;
  return a * sqrt(1 + q * q);
}

float ldexpf(float x, int exponent) { return (float)ldexp(x, exponent); }
float frexpf(float x, int *exponent) { return (float)frexp(x, exponent); }

float sinhf(float x) { return (float)sinh(x); }
float coshf(float x) { return (float)cosh(x); }
float tanhf(float x) { return (float)tanh(x); }
float asinhf(float x) { return (float)asinh(x); }
float acoshf(float x) { return (float)acosh(x); }
float atanhf(float x) { return (float)atanh(x); }
float expm1f(float x) { return (float)expm1(x); }
float log1pf(float x) { return (float)log1p(x); }
float cbrtf(float x) { return (float)cbrt(x); }
float hypotf(float x, float y) { return (float)hypot(x, y); }
