// SPDX-License-Identifier: BSD-3-Clause
//
// vk-cts compat (vk-cts(8)): <signal.h>, which the libc doesn't have (a process ends only by exiting, spawn(2)): the
// names the CTS compiles against and calls that say they can't (compat.c). Its crash handler is off
// (--deqp-crashhandler=disable), and a crash is the runner's to see.
#pragma once

#ifdef __cplusplus
extern "C" {
#endif

typedef int sig_atomic_t;
typedef unsigned long sigset_t;
typedef void (*sighandler_t)(int);

#define SIGHUP 1
#define SIGINT 2
#define SIGQUIT 3
#define SIGILL 4
#define SIGTRAP 5
#define SIGABRT 6
#define SIGBUS 7
#define SIGFPE 8
#define SIGKILL 9
#define SIGSEGV 11
#define SIGPIPE 13
#define SIGALRM 14
#define SIGTERM 15
#define SIG_DFL ((sighandler_t)0)
#define SIG_IGN ((sighandler_t)1)
#define SIG_ERR ((sighandler_t)-1)

struct sigaction {
  sighandler_t sa_handler;
  sigset_t sa_mask;
  int sa_flags;
};

sighandler_t signal(int signal, sighandler_t handler);
int sigaction(int signal, const struct sigaction *action, struct sigaction *old);
int sigemptyset(sigset_t *set);
int raise(int signal);

#ifdef __cplusplus
}
#endif
