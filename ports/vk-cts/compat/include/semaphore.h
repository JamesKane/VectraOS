// SPDX-License-Identifier: BSD-3-Clause
//
// vk-cts compat (vk-cts(8)): <semaphore.h>, which the libc doesn't have, over its pthreads: a counter under a mutex
// and a condition, for the CTS's deSemaphore (threads of one process, never shared between processes).
#pragma once

#include <pthread.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
  pthread_mutex_t mutex;
  pthread_cond_t cond;
  unsigned int value;
} sem_t;

static inline int sem_init(sem_t *sem, int shared, unsigned int value) {
  (void)shared;
  sem->value = value;
  if (pthread_mutex_init(&sem->mutex, 0) != 0) return -1;
  return pthread_cond_init(&sem->cond, 0) == 0 ? 0 : -1;
}

static inline int sem_destroy(sem_t *sem) {
  pthread_cond_destroy(&sem->cond);
  pthread_mutex_destroy(&sem->mutex);
  return 0;
}

static inline int sem_post(sem_t *sem) {
  pthread_mutex_lock(&sem->mutex);
  sem->value++;
  pthread_cond_signal(&sem->cond);
  pthread_mutex_unlock(&sem->mutex);
  return 0;
}

static inline int sem_wait(sem_t *sem) {
  pthread_mutex_lock(&sem->mutex);
  while (sem->value == 0) pthread_cond_wait(&sem->cond, &sem->mutex);
  sem->value--;
  pthread_mutex_unlock(&sem->mutex);
  return 0;
}

static inline int sem_trywait(sem_t *sem) {
  int ok = 0;
  pthread_mutex_lock(&sem->mutex);
  if (sem->value > 0) {
    sem->value--;
    ok = 1;
  }
  pthread_mutex_unlock(&sem->mutex);
  return ok ? 0 : -1;
}

#ifdef __cplusplus
}
#endif
