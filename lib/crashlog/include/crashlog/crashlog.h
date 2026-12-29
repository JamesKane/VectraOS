// SPDX-License-Identifier: BSD-2-Clause
// Crash records (services §3.11): merged when the same fault comes again within
// 10 s, at most 32 of them and 4 MiB, the one longest unseen evicted first. Pure:
// the caller gives the arena the text lives in, and the time.
#pragma once
#include <stddef.h>
#include <stdint.h>

#define CRASH_RECORDS 32
#define CRASH_BYTES (4u << 20) // the arena to give it
#define CRASH_MERGE_WINDOW (10ull * 1000000000ull)
#define CRASH_PROGRAM_MAX 64 // with the NUL, as are the other two
#define CRASH_EXCEPTION_MAX 32
#define CRASH_OBJECT_MAX 64

enum crash_kind { CRASH_USER, CRASH_KERNEL };

// One fault. body is the text after the header line: registers, backtrace and
// objects.
struct crash_event {
    enum crash_kind kind;
    const char *program, *exception, *object; // object holds the pc
    uint64_t offset;                          // of the pc in it
    uint64_t pc, address, pid, tid, time;     // time in ns
    const char *body;
    size_t body_length;
};

struct crash_record {
    uint64_t number; // the N of /data/crash/N, from 1
    enum crash_kind kind;
    uint32_t count;
    char program[CRASH_PROGRAM_MAX], exception[CRASH_EXCEPTION_MAX], object[CRASH_OBJECT_MAX];
    uint64_t offset, pc, address, pid, tid;
    uint64_t first_time, last_time;
    size_t body_at, body_length; // in the arena
};

struct crash_store {
    struct crash_record record[CRASH_RECORDS]; // in order of number
    unsigned count;
    char *arena;
    size_t size, used; // used: by bodies
    uint64_t next;
};

void crash_store_init(struct crash_store *s, char *arena, size_t size);
// Records a fault and gives its record's number. A fault merged into a record
// only raises its count and times: the first one's detail is kept.
uint64_t crash_add(struct crash_store *s, const struct crash_event *e);
// Puts back a record kept elsewhere, such as on the volume; a fault like it
// merges with it. False if that number is there already.
bool crash_restore(struct crash_store *s, uint64_t number, uint32_t count,
                   const struct crash_event *e);
const struct crash_record *crash_find(const struct crash_store *s, uint64_t number);
const char *crash_body(const struct crash_store *s, const struct crash_record *r);
// The record as /data/crash/N reads: the header line, then the body. Writes at
// most size bytes, adds no NUL and returns the length the whole needs.
size_t crash_format(const struct crash_store *s, const struct crash_record *r, char *out,
                    size_t size);
