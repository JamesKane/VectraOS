// SPDX-License-Identifier: BSD-2-Clause
#pragma once
#include <rt/string.h>
#include <session/session.h>

#if __STDC_HOSTED__
#include <string.h>
#endif

#define SESSION_PAGES(half) ((2 * (uint64_t)(half) + QUEUE_AREA) / VX_PAGE_SIZE)

// The halves are shared with the peer: a word at a time, once.
static inline void session_copy_out(uint8_t *to, const uint8_t *from, size_t n)
{
    for (size_t at = 0; at + 8 <= n; at += 8) {
        uint64_t word = *(const volatile uint64_t *)(const void *)(from + at);
        memcpy(to + at, &word, 8);
    }
}

static inline void session_copy_in(uint8_t *to, const uint8_t *from, size_t n)
{
    for (size_t at = 0; at + 8 <= n; at += 8) {
        uint64_t word;
        memcpy(&word, from + at, 8);
        *(volatile uint64_t *)(void *)(to + at) = word;
    }
}

// The handles at a message's tail become the set's.
static inline void session_take_handles(struct wire_handles *set, const struct vx_msg *m)
{
    uint32_t n = m->handles <= WIRE_HANDLES && m->handles <= m->words && m->words <= VX_MSG_WORDS
                     ? m->handles
                     : 0;
    set->count = n;
    for (uint32_t i = 0; i < n; i++)
        set->handle[i].value = (vx_handle)m->word[m->words - n + i];
}

static inline void session_put_handles(struct vx_msg *m, const struct wire_handles *set)
{
    for (uint32_t i = 0; i < set->count; i++)
        m->word[m->words++] = set->handle[i].value;
    m->handles = set->count;
}
