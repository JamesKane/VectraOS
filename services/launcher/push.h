// SPDX-License-Identifier: BSD-2-Clause
// Pushed files and pushed programs (M05-2): /svc/launcher/push, which gate
// drives. Push staging is the one place a pushed byte becomes executable.
#pragma once
#include <node/tree.h>
#include "internal.h"

// Adds push/ under /svc/launcher.
void push_setup(struct treenode *launcher);
// A registered child ended: it may be the program that is running.
void push_child_ended(const struct child *c);
// For the worker: the badges of the run are to be told to their servers before
// the program starts. True: *job is filled.
bool push_job(struct job *job);
void push_job_done(void);
