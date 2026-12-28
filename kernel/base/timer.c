// SPDX-License-Identifier: BSD-2-Clause
#include <kbase/timer.h>

static _Atomic uint32_t priorities = 0x9E3779B9;

static bool before(const struct timer *a, const struct timer *b)
{
    return a->latest != b->latest ? a->latest < b->latest : (uintptr_t)a < (uintptr_t)b;
}

// Splits into those before `at` and those after.
static void split(struct timer *t, const struct timer *at, struct timer **low, struct timer **high)
{
    while (t) {
        if (before(t, at)) {
            *low = t;
            low = &t->right;
            t = t->right;
        } else {
            *high = t;
            high = &t->left;
            t = t->left;
        }
    }
    *low = *high = nullptr;
}

static void join(struct timer **into, struct timer *low, struct timer *high)
{
    while (low && high) {
        if (low->priority > high->priority) {
            *into = low;
            into = &low->right;
            low = low->right;
        } else {
            *into = high;
            into = &high->left;
            high = high->left;
        }
    }
    *into = low ? low : high;
}

void timer_heap_insert(struct timer **root, struct timer *t)
{
    t->priority = atomic_fetch_add(&priorities, 0x61C88647);
    while (*root && (*root)->priority >= t->priority)
        root = before(t, *root) ? &(*root)->left : &(*root)->right;
    split(*root, t, &t->left, &t->right);
    *root = t;
}

void timer_heap_remove(struct timer **root, struct timer *t)
{
    while (*root != t)
        root = before(t, *root) ? &(*root)->left : &(*root)->right;
    join(root, t->left, t->right);
}

struct timer *timer_heap_first(struct timer *root)
{
    while (root && root->left)
        root = root->left;
    return root;
}
