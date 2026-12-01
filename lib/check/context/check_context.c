// Coroutines for the model checker (lib/check), one OS thread running at a
// time. C because Swift can't call makecontext (it is variadic) and the
// switch has to be one the Swift runtime survives. Host only.
//
// Linux: ucontext (glibc wants _GNU_SOURCE).
//
// macOS: a fiber is a thread, handed a baton. libc's ucontext there is
// deprecated and, under Swift, ended in heap corruption (the same checks
// pass on Linux): the runtime keeps per-thread state that does not follow a
// stack switch under it. A thread of its own per fiber keeps that state
// apart, at the price of a slower switch (a condition variable, not a few
// registers). The baton keeps the checker's one-at-a-time order, so the
// interleavings explored are the same.

#define _GNU_SOURCE
#include "check_context.h"

#include <stdlib.h>

#ifdef __APPLE__

#include <pthread.h>

struct check_fiber {
  pthread_t thread;
  pthread_mutex_t lock;
  pthread_cond_t changed;
  void (*entry)(void *);
  void *argument;
  size_t stack_size;
  _Bool fiber_turn;  // the baton: the fiber runs when set, the resumer when clear
  _Bool started;
  _Bool finished;
  _Bool dropped;  // freed unfinished: the thread ends where it stands
};

static _Thread_local check_fiber *current;

static void *fiber_main(void *argument) {
  check_fiber *fiber = argument;
  current = fiber;
  fiber->entry(fiber->argument);
  pthread_mutex_lock(&fiber->lock);
  fiber->finished = 1;
  fiber->fiber_turn = 0;
  pthread_cond_broadcast(&fiber->changed);
  pthread_mutex_unlock(&fiber->lock);
  return NULL;
}

check_fiber *check_fiber_new(size_t stack_size, void (*entry)(void *), void *argument) {
  check_fiber *fiber = calloc(1, sizeof *fiber);
  pthread_mutex_init(&fiber->lock, NULL);
  pthread_cond_init(&fiber->changed, NULL);
  fiber->entry = entry;
  fiber->argument = argument;
  fiber->stack_size = stack_size;
  return fiber;
}

_Bool check_fiber_resume(check_fiber *fiber) {
  if (fiber->finished) return 1;
  pthread_mutex_lock(&fiber->lock);
  fiber->fiber_turn = 1;
  if (!fiber->started) {
    fiber->started = 1;
    pthread_attr_t attributes;
    pthread_attr_init(&attributes);
    pthread_attr_setstacksize(&attributes, fiber->stack_size);
    pthread_create(&fiber->thread, &attributes, fiber_main, fiber);
    pthread_attr_destroy(&attributes);
  } else {
    pthread_cond_broadcast(&fiber->changed);
  }
  while (fiber->fiber_turn) pthread_cond_wait(&fiber->changed, &fiber->lock);
  _Bool finished = fiber->finished;
  pthread_mutex_unlock(&fiber->lock);
  return finished;
}

void check_fiber_yield(void) {
  check_fiber *fiber = current;
  pthread_mutex_lock(&fiber->lock);
  fiber->fiber_turn = 0;
  pthread_cond_broadcast(&fiber->changed);
  while (!fiber->fiber_turn) pthread_cond_wait(&fiber->changed, &fiber->lock);
  _Bool dropped = fiber->dropped;
  pthread_mutex_unlock(&fiber->lock);
  if (dropped) pthread_exit(NULL);
}

void check_fiber_free(check_fiber *fiber) {
  if (fiber->started) {
    if (!fiber->finished) {
      pthread_mutex_lock(&fiber->lock);
      fiber->dropped = 1;
      fiber->fiber_turn = 1;
      pthread_cond_broadcast(&fiber->changed);
      pthread_mutex_unlock(&fiber->lock);
    }
    pthread_join(fiber->thread, NULL);
  }
  pthread_cond_destroy(&fiber->changed);
  pthread_mutex_destroy(&fiber->lock);
  free(fiber);
}

#else

#include <ucontext.h>

struct check_fiber {
  ucontext_t context;
  ucontext_t *caller;
  void (*entry)(void *);
  void *argument;
  void *stack;
  _Bool finished;
};

static _Thread_local check_fiber *current;
static _Thread_local check_fiber *starting;  // makecontext passes no pointer portably

static void trampoline(void) {
  check_fiber *fiber = starting;
  fiber->entry(fiber->argument);
  fiber->finished = 1;
  // Returning resumes uc_link: the caller of the last resume.
}

check_fiber *check_fiber_new(size_t stack_size, void (*entry)(void *), void *argument) {
  check_fiber *fiber = calloc(1, sizeof *fiber);
  fiber->stack = malloc(stack_size);
  fiber->entry = entry;
  fiber->argument = argument;
  getcontext(&fiber->context);
  fiber->context.uc_stack.ss_sp = fiber->stack;
  fiber->context.uc_stack.ss_size = stack_size;
  fiber->caller = calloc(1, sizeof(ucontext_t));
  fiber->context.uc_link = fiber->caller;
  makecontext(&fiber->context, trampoline, 0);
  return fiber;
}

_Bool check_fiber_resume(check_fiber *fiber) {
  if (fiber->finished) return 1;
  check_fiber *previous = current;
  current = fiber;
  starting = fiber;
  swapcontext(fiber->caller, &fiber->context);
  current = previous;
  return fiber->finished;
}

void check_fiber_yield(void) {
  check_fiber *fiber = current;
  swapcontext(&fiber->context, fiber->caller);
}

void check_fiber_free(check_fiber *fiber) {
  free(fiber->caller);
  free(fiber->stack);
  free(fiber);
}

#endif
