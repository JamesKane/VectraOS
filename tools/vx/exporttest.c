// SPDX-License-Identifier: BSD-2-Clause
#include <string.h>

#include "export.h"
#include "exporttest.h"
#include "vx.h"

static struct ninep_str string(const char *s)
{
    return (struct ninep_str){s, (uint16_t)strlen(s)};
}

static bool error_is(const struct ninep_msg *r, const char *why)
{
    return r->type == NINEP_RERROR && r->ename.n == strlen(why) &&
           !memcmp(r->ename.s, why, r->ename.n);
}

// A file's bytes, read `count` at a time. -1: not read.
static long long slurp(struct export_client *e, uint32_t fid, uint32_t count, uint8_t head[64])
{
    if (export_call(e, (struct ninep_msg){.type = NINEP_TOPEN, .fid = fid})->type != NINEP_ROPEN)
        return -1;
    long long offset = 0;
    while (offset < 1 << 26) {
        const struct ninep_msg *r = export_call(
            e, (struct ninep_msg){
                   .type = NINEP_TREAD, .fid = fid, .offset = (uint64_t)offset, .count = count});
        if (r->type != NINEP_RREAD)
            return -1;
        if (!r->count)
            return offset;
        if (!offset && head)
            memcpy(head, r->data, r->count < 64 ? r->count : 64);
        offset += r->count;
    }
    return -1;
}

static bool has(struct export_client *e, uint32_t fid, const char *want)
{
    static char text[65536];
    size_t n = 0;
    if (export_call(e, (struct ninep_msg){.type = NINEP_TOPEN, .fid = fid})->type != NINEP_ROPEN)
        return false;
    while (n < sizeof text - 1) {
        const struct ninep_msg *r = export_call(
            e, (struct ninep_msg){.type = NINEP_TREAD, .fid = fid, .offset = n, .count = 4096});
        if (r->type != NINEP_RREAD)
            return false;
        if (!r->count)
            break;
        size_t take = r->count < sizeof text - 1 - n ? r->count : sizeof text - 1 - n;
        memcpy(text + n, r->data, take);
        n += take;
    }
    text[n] = '\0';
    return strstr(text, want) != nullptr;
}

// The log, as the shipped system exports it.
static const char *log_export(void)
{
    struct export_client *e = export_open("test", "log");
    if (!e)
        return "the log was not exported";
    const char *failure = nullptr;
    if (!export_walk(e, 1, "log") || !has(e, 1, "seq="))
        failure = "the exported log did not read";
    else if (!export_walk(e, 2, "status") || !has(e, 2, "slots="))
        failure = "the log's status did not read";
    // Reading is all there is.
    else if (!export_walk(e, 3, "ctl") ||
             !error_is(export_call(e, (struct ninep_msg){.type = NINEP_TOPEN, .fid = 3, .mode = 1}),
                       "read only file system") ||
             !error_is(export_call(e, (struct ninep_msg){.type = NINEP_TREMOVE, .fid = 3}),
                       "read only file system") ||
             !error_is(
                 export_call(
                     e, (struct ninep_msg){.type = NINEP_TCREATE, .fid = 0, .name = string("x")}),
                 "read only file system"))
        failure = "a write was not refused as one";
    export_close(e);
    return failure;
}

// Directories, "..", and a file of many messages.
static const char *boot_export(void)
{
    struct export_client *e = export_open("test", "boot");
    if (!e)
        return "the boot image was not exported";
    const char *failure = nullptr;
    uint8_t head[64] = {};
    const struct ninep_msg *r;
    if (!export_walk(e, 1, "manifests/gate") || !has(e, 1, "service gate")) {
        failure = "a manifest did not read";
    } else if (!export_walk(e, 2, "../../../manifests/../bin/gate")) {
        failure = "a walk with .. did not stay in the tree";
    } else if ((r = export_call(e, (struct ninep_msg){.type = NINEP_TSTAT, .fid = 2}))->type !=
               NINEP_RSTAT) {
        failure = "a stat failed";
    } else {
        long long size = (long long)r->stat.length;
        if (size < 16384 || slurp(e, 2, 8192, head) != size || memcmp(head, "\177ELF", 4) != 0)
            failure = "a program did not read whole";
    }
    // A directory, a few entries a read.
    unsigned entries = 0;
    bool found = false;
    if (!failure &&
        (!export_walk(e, 3, "bin") ||
         export_call(e, (struct ninep_msg){.type = NINEP_TOPEN, .fid = 3})->type != NINEP_ROPEN))
        failure = "a directory did not open";
    for (uint64_t offset = 0; !failure;) {
        r = export_call(
            e, (struct ninep_msg){.type = NINEP_TREAD, .fid = 3, .offset = offset, .count = 160});
        if (r->type != NINEP_RREAD) {
            failure = "a directory did not read";
        } else if (!r->count) {
            break;
        } else {
            offset += r->count;
            for (size_t at = 0; at < r->count; entries++) {
                struct ninep_stat s;
                size_t n = ninep_stat_decode(r->data + at, r->count - at, &s);
                if (!n) {
                    failure = "a directory entry is not one";
                    break;
                }
                found |= s.name.n == 4 && !memcmp(s.name.s, "gate", 4);
                at += n;
            }
        }
    }
    if (!failure && (entries < 5 || !found))
        failure = "the directory is not what it should be";
    export_close(e);
    return failure;
}

const char *export_peer(void)
{
    const char *failure = log_export();
    if (!failure)
        failure = boot_export();
    if (failure)
        return failure;
    // What gate holds for itself is not there to be asked for.
    static const char *const never[] = {"factotum", "node", "net", "launcher", "esp", "svc"};
    for (size_t i = 0; i < sizeof never / sizeof *never; i++) {
        struct export_client *e = export_open("test", never[i]);
        if (e) {
            export_close(e);
            return "something that is not exported was";
        }
    }
    return nullptr;
}
