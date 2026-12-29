// SPDX-License-Identifier: BSD-2-Clause
// Every operation of a batch, its errors and its limits (system §4.2 to §4.3,
// §4.7). Waiting, watching and capabilities are in test_held.c.
#include "rig.h"

static void render_status(void *ctx, struct nodetree_text *out)
{
    nodetree_printf(out, "state %s\ncount %d\n", (const char *)ctx, 7);
}

static char last_command[64];

static enum node_error on_command(void *ctx, const char *text, size_t n)
{
    (void)ctx;
    CHECK(n < sizeof last_command);
    memcpy(last_command, text, n);
    last_command[n] = 0;
    return strcmp(last_command, "nope") ? NODE_OK : NODE_ERROR_UNSUPPORTED;
}

// A device of 8 bytes.
static uint8_t registers[8];
static unsigned device_reads, synced;

static uint64_t device_size(void *ctx)
{
    (void)ctx;
    return sizeof registers;
}

static enum node_error device_read(void *ctx, void *open, uint64_t offset, uint8_t *buffer,
                                   uint32_t max, uint32_t *count)
{
    (void)ctx;
    CHECK(!open && offset + max <= sizeof registers);
    device_reads++;
    memcpy(buffer, registers + offset, max);
    *count = max;
    return NODE_OK;
}

static enum node_error device_write(void *ctx, void *open, uint64_t offset, const uint8_t *data,
                                    uint32_t size, uint32_t *count)
{
    (void)ctx;
    (void)open;
    if (offset >= sizeof registers)
        return NODE_ERROR_NO_SPACE;
    *count = offset + size > sizeof registers ? (uint32_t)(sizeof registers - offset) : size;
    memcpy(registers + offset, data, *count);
    return NODE_OK;
}

static enum node_error device_sync(void *ctx)
{
    (void)ctx;
    synced++;
    return NODE_ERROR_IO;
}

static const struct nodetree_file_ops device = {
    .size = device_size, .read = device_read, .write = device_write, .sync = device_sync};

static struct treenode *build(void)
{
    struct treenode *root = nodetree_root(rig.tree);
    struct treenode *bin = dir(root, "bin");
    CHECK(nodetree_add_bytes(bin, "rc", "hello", 5, 0));
    CHECK(nodetree_add_bytes(root, "note", "abc", 3, 16));
    CHECK(nodetree_add_text(root, "status", render_status, nullptr, "up"));
    CHECK(nodetree_add_text(root, "ctl", nullptr, on_command, nullptr));
    CHECK(nodetree_add_file(root, "dev", &device, nullptr));
    CHECK(nodetree_add_client_dir(root, "tmp", nullptr));
    return root;
}

static void walking(void)
{
    rig_up();
    struct treenode *root = build();
    CHECK(!nodetree_add_dir(root, "bin") && !nodetree_add_dir(root, "") &&
          !nodetree_add_dir(root, ".") && !nodetree_add_dir(root, "..") &&
          !nodetree_add_dir(root, "a/b"));
    struct client *c = attach(root, ALL, 0);

    node_build_walk(&c->b, 0, 1, "bin/rc");
    node_build_stat(&c->b, 1, NODE_FIELDS_NAME | NODE_FIELDS_SIZE | NODE_FIELDS_MTIME);
    node_build_walk(&c->b, 1, 2, ""); // a copy of the fid
    node_build_stat(&c->b, 2, 0);
    node_build_walk(&c->b, 0, 3, "bin");
    node_build_walk(&c->b, 3, 3, "rc"); // onto itself
    OK(c);
    CHECK(RESULT(c, 0, walk)->qids.count == 2);
    CHECK(RESULT(c, 0, walk)->qids.data[0].kind == NODE_KIND_DIRECTORY);
    CHECK(RESULT(c, 0, walk)->qids.data[1].kind == NODE_KIND_FILE);
    const struct node_stat *st = &RESULT(c, 1, stat)->stat;
    CHECK(string_is(st->name, "rc") && st->size == 5 && st->mtime == 1000);
    CHECK(st->qid.path == RESULT(c, 0, walk)->qids.data[1].path);
    st = &RESULT(c, 3, stat)->stat;
    CHECK(!st->name.count && !st->size && !st->mtime && !st->attributes.count);
    CHECK(st->qid.path == RESULT(c, 0, walk)->qids.data[1].path);

    // All names or nothing: the fid is not bound.
    node_build_walk(&c->b, 0, 4, "bin/nothing");
    FAILS(c, NODE_ERROR_NOT_FOUND, 0);
    node_build_stat(&c->b, 4, 0);
    FAILS(c, NODE_ERROR_INVALID, 0);
    node_build_walk(&c->b, 0, 4, "note/x");
    FAILS(c, NODE_ERROR_NOT_DIRECTORY, 0);
    node_build_walk(&c->b, 0, 4, "bin/..");
    FAILS(c, NODE_ERROR_BAD_NAME, 0);
    node_build_walk(&c->b, 0, 4, ".");
    FAILS(c, NODE_ERROR_BAD_NAME, 0);
    char name[300];
    memset(name, 'a', sizeof name);
    name[256] = 0;
    node_build_walk(&c->b, 0, 4, name);
    FAILS(c, NODE_ERROR_BAD_NAME, 0);
    name[255] = 0;
    node_build_walk(&c->b, 0, 4, name);
    FAILS(c, NODE_ERROR_NOT_FOUND, 0);
    node_build_walk(&c->b, 0, 4, "a/a/a/a/a/a/a/a/a/a/a/a/a/a/a/a/a");
    FAILS(c, NODE_ERROR_TOO_MANY_NAMES, 0);
    node_build_walk(&c->b, 9, 4, "");
    FAILS(c, NODE_ERROR_INVALID, 0);  // no such fid
    node_build_walk(&c->b, 0, 1, ""); // bound, and not where it starts
    FAILS(c, NODE_ERROR_INVALID, 0);
    node_build_walk(&c->b, 1, 0, ""); // fid 0 stays the root
    FAILS(c, NODE_ERROR_INVALID, 0);
    node_build_walk(&c->b, 0, 0, "bin");
    FAILS(c, NODE_ERROR_INVALID, 0);
    node_build_walk(&c->b, 0, 0, "");
    FAILS(c, NODE_ERROR_INVALID, 0);
    node_build_clunk(&c->b, 0);
    FAILS(c, NODE_ERROR_INVALID, 0);
    node_build_clunk(&c->b, 1);
    node_build_clunk(&c->b, 1);
    FAILS(c, NODE_ERROR_INVALID, 1); // the first one stays done
    node_build_walk(&c->b, 0, 1, "bin");
    OK(c);
    rig_down();
}

static void rights(void)
{
    rig_up();
    struct treenode *root = build();
    struct treenode *ro = dir(root, "ro");
    CHECK(nodetree_add_bytes(ro, "f", "x", 1, 8));
    nodetree_set_rights(ro, NODE_RIGHTS_READ);
    struct client *c = attach(root, ALL, 0);
    // What a node does not allow is lost on the way through it.
    node_build_walk(&c->b, 0, 1, "ro/f");
    node_build_read(&c->b, 1, 0, 8, 0);
    node_build_write(&c->b, 1, 0, "y", 1, 0);
    FAILS(c, NODE_ERROR_DENIED, 2);
    node_build_attenuate(&c->b, 1, ALL); // nothing comes back
    node_build_write(&c->b, 1, 0, "y", 1, 0);
    FAILS(c, NODE_ERROR_DENIED, 1);

    node_build_walk(&c->b, 0, 2, "");
    node_build_attenuate(&c->b, 2, 0);
    node_build_walk(&c->b, 2, 3, "bin/rc"); // walking and stat need nothing
    node_build_stat(&c->b, 3, NODE_FIELDS_SIZE);
    node_build_read(&c->b, 3, 0, 8, 0);
    FAILS(c, NODE_ERROR_DENIED, 4);
    node_build_readdir(&c->b, 2, 0, 10, 0);
    FAILS(c, NODE_ERROR_DENIED, 0);
    node_build_walk(&c->b, 2, 4, "tmp");
    node_build_create(&c->b, 4, 5, "f", NODE_KIND_FILE, false);
    FAILS(c, NODE_ERROR_DENIED, 1);
    node_build_watch(&c->b, 2, 0);
    FAILS(c, NODE_ERROR_DENIED, 0);
    node_build_setstat(&c->b, 3, nullptr, nullptr, nullptr);
    FAILS(c, NODE_ERROR_DENIED, 0);
    node_build_attenuate(&c->b, 9, 0);
    FAILS(c, NODE_ERROR_INVALID, 0);

    // A session's own rights, and a root below a restricted node.
    struct client *d = attach(nodetree_at(rig.tree, "/ro/f"), ALL, 0);
    node_build_write(&d->b, 0, 0, "y", 1, 0);
    FAILS(d, NODE_ERROR_DENIED, 0);
    node_build_read(&d->b, 0, 0, 1, 0);
    OK(d);
    rig_down();
}

static void listing(void)
{
    rig_up();
    struct treenode *root = nodetree_root(rig.tree);
    struct treenode *d = dir(root, "d");
    for (unsigned i = 0; i < 300; i++) {
        char name[16];
        snprintf(name, sizeof name, "f%u", i);
        CHECK(nodetree_add_bytes(d, name, "", 0, 0));
    }
    struct client *c = attach(root, ALL, 0);
    node_build_walk(&c->b, 0, 1, "d");
    node_build_readdir(&c->b, 1, 0, 2, NODE_FIELDS_NAME);
    OK(c);
    const struct node_outcome_readdir *r = RESULT(c, 1, readdir);
    CHECK(r->entries.count == 2 && !r->done && string_is(r->entries.data[0].name, "f0"));
    uint64_t cursor = r->entries.data[1].qid.path;
    // A removal before the cursor, and at it, shifts nothing.
    nodetree_remove(nodetree_at(rig.tree, "/d/f0"));
    nodetree_remove(nodetree_at(rig.tree, "/d/f1"));
    node_build_readdir(&c->b, 1, cursor, 1000, NODE_FIELDS_NAME);
    OK(c);
    r = RESULT(c, 0, readdir);
    CHECK(r->entries.count == NODE_MAX_PAGE_ENTRIES && !r->done);
    CHECK(string_is(r->entries.data[0].name, "f2"));
    cursor = r->entries.data[r->entries.count - 1].qid.path;
    node_build_readdir(&c->b, 1, cursor, 1000, NODE_FIELDS_NAME);
    OK(c);
    r = RESULT(c, 0, readdir);
    CHECK(r->entries.count == 300 - 2 - 256 && r->done);
    node_build_readdir(&c->b, 1, UINT64_MAX, 1, 0);
    OK(c);
    CHECK(!RESULT(c, 0, readdir)->entries.count && RESULT(c, 0, readdir)->done);
    node_build_readdir(&c->b, 1, 0, 0, 0);
    FAILS(c, NODE_ERROR_INVALID, 0);
    node_build_walk(&c->b, 0, 2, "d/f2");
    node_build_readdir(&c->b, 2, 0, 1, 0);
    FAILS(c, NODE_ERROR_NOT_DIRECTORY, 1);

    // A page is at most 32 KiB.
    struct treenode *big = dir(root, "big");
    static char long_name[256];
    memset(long_name, 'n', 255);
    for (unsigned i = 0; i < 200; i++) {
        snprintf(long_name, 8, "%06u", i);
        long_name[6] = 'n';
        CHECK(nodetree_add_dir(big, long_name));
    }
    node_build_walk(&c->b, 0, 3, "big");
    node_build_readdir(&c->b, 3, 0, 256, NODE_FIELDS_NAME);
    OK(c);
    r = RESULT(c, 1, readdir);
    CHECK(!r->done && r->entries.count == NODE_MAX_PAGE / (64 + 256));
    // Two pages fit one reply; a third has no room for one entry.
    node_build_readdir(&c->b, 3, 0, 256, NODE_FIELDS_NAME);
    node_build_readdir(&c->b, 3, 0, 256, NODE_FIELDS_NAME);
    node_build_readdir(&c->b, 3, 0, 256, NODE_FIELDS_NAME);
    FAILS(c, NODE_ERROR_INVALID, 2);
    CHECK(c->reply.size <= WIRE_MAX);
    // With less room a page is cut short.
    struct client *small = attach(root, ALL, 48 * 1024);
    node_build_walk(&small->b, 0, 3, "big");
    node_build_readdir(&small->b, 3, 0, 256, NODE_FIELDS_NAME);
    node_build_readdir(&small->b, 3, 0, 256, NODE_FIELDS_NAME);
    OK(small);
    CHECK(RESULT(small, 2, readdir)->entries.count < RESULT(small, 1, readdir)->entries.count);
    CHECK(!RESULT(small, 2, readdir)->done && small->reply.size <= 48 * 1024);
    rig_down();
}

static unsigned refreshed;

static void refresh(void *ctx, struct treenode *d)
{
    (void)ctx;
    char name[16];
    snprintf(name, sizeof name, "p%u", ++refreshed);
    CHECK(nodetree_add_bytes(d, name, "", 0, 0));
}

static void refreshing(void)
{
    rig_up();
    refreshed = 0;
    CHECK(nodetree_add_refresh_dir(nodetree_root(rig.tree), "proc", refresh, nullptr));
    struct client *c = attach(nodetree_root(rig.tree), ALL, 0);
    node_build_walk(&c->b, 0, 1, "proc");
    node_build_walk(&c->b, 1, 2, "p1"); // the walk through it brought it up to date
    node_build_readdir(&c->b, 1, 0, 10, NODE_FIELDS_NAME);
    OK(c);
    CHECK(refreshed == 2 && RESULT(c, 2, readdir)->entries.count == 2);
    // A refreshed directory is not the client's to make things in.
    node_build_create(&c->b, 1, 3, "x", NODE_KIND_FILE, false);
    FAILS(c, NODE_ERROR_DENIED, 0);
    rig_down();
}

static void reading_and_writing(void)
{
    rig_up();
    struct treenode *root = build();
    struct client *c = attach(root, ALL, 0);
    node_build_walk(&c->b, 0, 1, "note");
    node_build_read(&c->b, 1, 1, 100, 0);
    node_build_read(&c->b, 1, 3, 100, 0);      // the end
    node_build_write(&c->b, 1, 5, "xy", 2, 0); // a gap, filled with zeros
    node_build_read(&c->b, 1, 0, 100, 0);
    OK(c);
    CHECK(read_is(c, 1, "bc") && read_is(c, 2, "") && RESULT(c, 3, write)->count == 2);
    CHECK(RESULT(c, 4, read)->data.count == 7 &&
          !memcmp(RESULT(c, 4, read)->data.data, "abc\0\0xy", 7));
    node_build_write(&c->b, 1, 15, "xy", 2, 0); // past the capacity: nothing
    FAILS(c, NODE_ERROR_NO_SPACE, 0);
    node_build_write(&c->b, 1, UINT64_MAX, "xy", 2, 0);
    FAILS(c, NODE_ERROR_NO_SPACE, 0);
    node_build_write(&c->b, 1, 15, "z", 1, 0);
    node_build_write(&c->b, 1, 100, "", 0, 0); // writing nothing changes nothing
    node_build_stat(&c->b, 1, NODE_FIELDS_SIZE);
    OK(c);
    CHECK(RESULT(c, 2, stat)->stat.size == 16 && !RESULT(c, 1, write)->count);
    static uint8_t much[NODE_MAX_IO + 1];
    node_build_write(&c->b, 1, 0, much, sizeof much, 0);
    FAILS(c, NODE_ERROR_INVALID, 0);

    node_build_walk(&c->b, 0, 2, "bin/rc");
    node_build_write(&c->b, 2, 0, "x", 1, 0);
    FAILS(c, NODE_ERROR_UNSUPPORTED, 1); // read-only
    node_build_read(&c->b, 0, 0, 1, 0);
    FAILS(c, NODE_ERROR_IS_DIRECTORY, 0);
    node_build_write(&c->b, 0, 0, "x", 1, 0);
    FAILS(c, NODE_ERROR_IS_DIRECTORY, 0);

    // Text is rendered on each read.
    node_build_walk(&c->b, 0, 3, "status");
    node_build_read(&c->b, 3, 0, NODE_MAX_IO, NODE_IO_FLAGS_PURE);
    node_build_read(&c->b, 3, 6, 2, 0);
    node_build_write(&c->b, 3, 0, "x", 1, 0);
    FAILS(c, NODE_ERROR_UNSUPPORTED, 3);
    CHECK(read_is(c, 1, "state up\ncount 7\n") && read_is(c, 2, "up"));

    // One command a write.
    node_build_walk(&c->b, 0, 4, "ctl");
    node_build_write(&c->b, 4, 99, "start a\n", 8, 0);
    OK(c);
    CHECK(RESULT(c, 1, write)->count == 8 && !strcmp(last_command, "start a"));
    node_build_write(&c->b, 4, 0, "a\nb", 3, 0);
    FAILS(c, NODE_ERROR_INVALID, 0);
    node_build_write(&c->b, 4, 0, "\n", 1, 0);
    FAILS(c, NODE_ERROR_INVALID, 0);
    node_build_write(&c->b, 4, 0, "a\0b", 3, 0);
    FAILS(c, NODE_ERROR_INVALID, 0);
    node_build_write(&c->b, 4, 0, "nope", 4, 0);
    FAILS(c, NODE_ERROR_UNSUPPORTED, 0);
    node_build_read(&c->b, 4, 0, 1, 0);
    FAILS(c, NODE_ERROR_UNSUPPORTED, 0);

    // A device: a length and two callbacks.
    memcpy(registers, "01234567", 8);
    device_reads = 0;
    node_build_walk(&c->b, 0, 5, "dev");
    node_build_stat(&c->b, 5, NODE_FIELDS_SIZE);
    node_build_read(&c->b, 5, 6, 100, 0);
    node_build_read(&c->b, 5, 8, 100, 0);
    node_build_read(&c->b, 5, 0, 100, NODE_IO_FLAGS_PURE); // not a pure file
    node_build_write(&c->b, 5, 6, "abcd", 4, 0);
    OK(c);
    CHECK(RESULT(c, 1, stat)->stat.size == 8 && read_is(c, 2, "67") && read_is(c, 3, "") &&
          read_is(c, 4, "") && RESULT(c, 5, write)->count == 2 && device_reads == 1);
    node_build_write(&c->b, 5, 8, "a", 1, 0);
    FAILS(c, NODE_ERROR_NO_SPACE, 0);
    node_build_sync(&c->b, 1); // nothing to keep
    node_build_sync(&c->b, 5);
    FAILS(c, NODE_ERROR_IO, 1);
    CHECK(synced == 1);
    rig_down();
}

static void creating(void)
{
    rig_up();
    struct treenode *root = build();
    struct client *c = attach(root, ALL, 0);
    node_build_walk(&c->b, 0, 1, "tmp");
    node_build_create(&c->b, 1, 2, "d", NODE_KIND_DIRECTORY, true);
    node_build_create(&c->b, 2, 3, "f", NODE_KIND_FILE, true);
    node_build_write(&c->b, 3, 0, "data", 4, 0);
    node_build_read(&c->b, 3, 0, 10, 0);
    node_build_create(&c->b, 2, 4, "f", NODE_KIND_FILE, false); // the one there
    node_build_read(&c->b, 4, 0, 10, 0);
    OK(c);
    CHECK(read_is(c, 4, "data") && read_is(c, 6, "data"));
    CHECK(RESULT(c, 2, create)->qid.path == RESULT(c, 5, create)->qid.path);
    node_build_create(&c->b, 2, 5, "f", NODE_KIND_FILE, true);
    FAILS(c, NODE_ERROR_EXISTS, 0);
    node_build_create(&c->b, 2, 5, "f", NODE_KIND_DIRECTORY, false);
    FAILS(c, NODE_ERROR_NOT_DIRECTORY, 0);
    node_build_create(&c->b, 1, 5, "d", NODE_KIND_FILE, false);
    FAILS(c, NODE_ERROR_IS_DIRECTORY, 0);
    node_build_create(&c->b, 1, 5, "a/b", NODE_KIND_FILE, false);
    FAILS(c, NODE_ERROR_BAD_NAME, 0);
    node_build_create(&c->b, 1, 5, "s", NODE_KIND_SERVICE, false);
    FAILS(c, NODE_ERROR_UNSUPPORTED, 0);
    node_build_create(&c->b, 3, 5, "x", NODE_KIND_FILE, false);
    FAILS(c, NODE_ERROR_NOT_DIRECTORY, 0);
    node_build_create(&c->b, 0, 5, "x", NODE_KIND_FILE, false);
    FAILS(c, NODE_ERROR_DENIED, 0); // the server's own directory
    node_build_create(&c->b, 1, 3, "x", NODE_KIND_FILE, false);
    FAILS(c, NODE_ERROR_INVALID, 0); // the fid is taken, and nothing is made
    CHECK(!nodetree_at(rig.tree, "/tmp/x"));
    node_build_create(&c->b, 2, 2, "g", NODE_KIND_FILE, false); // over the directory's fid
    node_build_stat(&c->b, 2, NODE_FIELDS_NAME);
    OK(c);
    CHECK(string_is(RESULT(c, 1, stat)->stat.name, "g"));

    node_build_walk(&c->b, 0, 6, "note");
    node_build_remove(&c->b, 6);
    FAILS(c, NODE_ERROR_DENIED, 1);
    node_build_remove(&c->b, 1);
    FAILS(c, NODE_ERROR_DENIED, 0);
    node_build_walk(&c->b, 1, 7, "d");
    node_build_remove(&c->b, 7);
    FAILS(c, NODE_ERROR_NOT_EMPTY, 1);
    node_build_remove(&c->b, 3);
    node_build_stat(&c->b, 3, 0); // the fid is there, the file is not
    FAILS(c, NODE_ERROR_NOT_FOUND, 1);
    node_build_read(&c->b, 4, 0, 1, 0);
    FAILS(c, NODE_ERROR_NOT_FOUND, 0);
    node_build_clunk(&c->b, 3);
    node_build_clunk(&c->b, 4);
    OK(c);
    rig_down();
}

static void renaming(void)
{
    rig_up();
    struct treenode *root = build();
    CHECK(nodetree_add_client_dir(root, "other", nullptr));
    struct client *c = attach(root, ALL, 0);
    node_build_walk(&c->b, 0, 1, "tmp");
    node_build_create(&c->b, 1, 2, "a", NODE_KIND_DIRECTORY, true);
    node_build_create(&c->b, 2, 3, "b", NODE_KIND_DIRECTORY, true);
    node_build_create(&c->b, 1, 4, "f", NODE_KIND_FILE, true);
    node_build_create(&c->b, 1, 5, "g", NODE_KIND_FILE, true);
    node_build_walk(&c->b, 0, 6, "other");
    OK(c);
    node_build_rename(&c->b, 4, 2, "moved", false);
    node_build_walk(&c->b, 1, 7, "a/moved");
    OK(c);
    node_build_rename(&c->b, 4, 6, "f", false);
    FAILS(c, NODE_ERROR_CROSS_DEVICE, 0);
    node_build_rename(&c->b, 4, 0, "f", false);
    FAILS(c, NODE_ERROR_DENIED, 0); // into the server's own directory
    node_build_rename(&c->b, 4, 5, "f", false);
    FAILS(c, NODE_ERROR_NOT_DIRECTORY, 0);
    node_build_rename(&c->b, 4, 1, "..", false);
    FAILS(c, NODE_ERROR_BAD_NAME, 0);
    node_build_rename(&c->b, 2, 3, "a", false);
    FAILS(c, NODE_ERROR_INVALID, 0); // below itself
    node_build_rename(&c->b, 2, 2, "a", false);
    FAILS(c, NODE_ERROR_INVALID, 0);
    node_build_rename(&c->b, 4, 1, "g", false);
    FAILS(c, NODE_ERROR_EXISTS, 0);
    node_build_rename(&c->b, 4, 1, "a", true);
    FAILS(c, NODE_ERROR_IS_DIRECTORY, 0);
    node_build_rename(&c->b, 3, 1, "g", true);
    FAILS(c, NODE_ERROR_NOT_DIRECTORY, 0);
    node_build_create(&c->b, 1, 8, "e", NODE_KIND_DIRECTORY, true);
    node_build_rename(&c->b, 8, 1, "a", true);
    FAILS(c, NODE_ERROR_NOT_EMPTY, 1);
    node_build_rename(&c->b, 4, 1, "g", true); // over a file
    node_build_stat(&c->b, 5, 0);
    FAILS(c, NODE_ERROR_NOT_FOUND, 1);
    node_build_rename(&c->b, 4, 1, "g", false); // to where it is
    OK(c);
    node_build_walk(&c->b, 0, 9, "bin");
    node_build_rename(&c->b, 9, 1, "bin", false);
    FAILS(c, NODE_ERROR_DENIED, 1);
    // Rights: remove on what moves, create on where to, remove to replace.
    node_build_walk(&c->b, 1, 10, "");
    node_build_attenuate(&c->b, 10, ALL & ~NODE_RIGHTS_REMOVE);
    node_build_walk(&c->b, 10, 11, "g");
    node_build_rename(&c->b, 11, 1, "h", false);
    FAILS(c, NODE_ERROR_DENIED, 3);
    node_build_create(&c->b, 1, 12, "h", NODE_KIND_FILE, true);
    node_build_rename(&c->b, 4, 10, "h", true);
    FAILS(c, NODE_ERROR_DENIED, 1);
    node_build_walk(&c->b, 1, 13, "");
    node_build_attenuate(&c->b, 13, ALL & ~NODE_RIGHTS_CREATE);
    node_build_rename(&c->b, 4, 13, "i", false);
    FAILS(c, NODE_ERROR_DENIED, 2);
    // By setstat the parent is the same, and needs create too.
    node_build_walk(&c->b, 1, 14, "g");
    node_build_attenuate(&c->b, 14, ALL & ~NODE_RIGHTS_CREATE);
    node_build_setstat(&c->b, 14, "j", nullptr, nullptr);
    FAILS(c, NODE_ERROR_DENIED, 2);
    // Nor what a session has as its root, whose parent it was not handed.
    struct client *only = attach(nodetree_at(rig.tree, "/tmp/g"), ALL, 0);
    node_build_setstat(&only->b, 0, "j", nullptr, nullptr);
    FAILS(only, NODE_ERROR_DENIED, 0);
    CHECK(nodetree_at(rig.tree, "/tmp/g"));
    rig_down();
}

// Attributes too large for the reply are left out of it, and nothing else is.
static void large_attributes(void)
{
    rig_up();
    struct treenode *root = nodetree_root(rig.tree);
    struct treenode *d = dir(root, "d");
    struct treenode *a = dir(d, "a");
    dir(d, "b");
    static uint8_t much[1 << 17];
    static const struct node_value_data large = {{sizeof much, much}};
    static const struct node_value_integer seven = {7};
    CHECK(nodetree_set_attribute(
              a, "large", &(struct node_value){.tag = NODE_VALUE_DATA, .data = &large}) == NODE_OK);
    CHECK(nodetree_set_attribute(
              a, "small", &(struct node_value){.tag = NODE_VALUE_INTEGER, .integer = &seven}) ==
          NODE_OK);
    struct client *c = attach(root, ALL, 0);
    node_build_walk(&c->b, 0, 1, "d");
    node_build_walk(&c->b, 0, 2, "d/a");
    node_build_stat(&c->b, 2, NODE_FIELDS_ATTRIBUTES);
    node_build_readdir(&c->b, 1, 0, 16, NODE_FIELDS_NAME | NODE_FIELDS_ATTRIBUTES);
    OK(c);
    const struct node_stat *st = &RESULT(c, 2, stat)->stat;
    CHECK(st->attributes.count == 1 && string_is(st->attributes.data[0].name, "small"));
    CHECK(RESULT(c, 3, readdir)->done && RESULT(c, 3, readdir)->entries.count == 2);
    // A client with little room for a reply sees the same.
    struct client *narrow = attach(root, ALL, 1024);
    node_build_walk(&narrow->b, 0, 1, "d");
    node_build_readdir(&narrow->b, 1, 0, 16, NODE_FIELDS_NAME | NODE_FIELDS_ATTRIBUTES);
    OK(narrow);
    CHECK(RESULT(narrow, 1, readdir)->entries.count);
    rig_down();
}

// What a client may read of a reply it did not make.
static void reply_checks(void)
{
    static struct node_builder b;
    node_build(&b);
    node_build_walk(&b, 0, 1, "a");
    node_build_read(&b, 1, 0, 8, 0);
    struct node_outcome o[2] = {{.tag = NODE_OUTCOME_WALK}, {.tag = NODE_OUTCOME_READ}};
    struct node_batch_reply reply = {.results = {2, o}};
    CHECK(node_reply_check(&b, &reply) == 0);
    reply.results.count = 1;
    CHECK(node_reply_check(&b, &reply) == NODE_ERROR_IO);
    reply.results.count = 0;
    CHECK(node_reply_check(&b, &reply) == NODE_ERROR_IO);
    reply.results.count = 2;
    o[1].tag = NODE_OUTCOME_WRITE;
    CHECK(node_reply_check(&b, &reply) == NODE_ERROR_IO);
    static const struct node_failure failed = {1, NODE_ERROR_DENIED}, none = {0, 0};
    reply.failure = &failed;
    CHECK(node_reply_check(&b, &reply) == NODE_ERROR_DENIED);
    reply.failure = &none;
    CHECK(node_reply_check(&b, &reply) == NODE_ERROR_IO);
}

static void changing(void)
{
    rig_up();
    struct treenode *root = build();
    struct client *c = attach(root, ALL, 0);
    static const int64_t mtime = 42;
    static const uint64_t zero = 0, two = 2, six = 6, huge = UINT64_C(1) << 40;
    node_build_walk(&c->b, 0, 1, "tmp");
    node_build_create(&c->b, 1, 2, "f", NODE_KIND_FILE, true);
    node_build_write(&c->b, 2, 0, "abcd", 4, 0);
    node_build_setstat(&c->b, 2, "g", &mtime, &two);
    node_build_setstat(&c->b, 2, nullptr, nullptr, &six);
    node_build_read(&c->b, 2, 0, 10, 0);
    node_build_setstat(&c->b, 2, nullptr, &mtime, nullptr);
    node_build_stat(&c->b, 2, NODE_FIELDS_NAME | NODE_FIELDS_MTIME | NODE_FIELDS_SIZE);
    node_build_setstat(&c->b, 2, nullptr, nullptr, nullptr); // 9P's sync
    OK(c);
    CHECK(RESULT(c, 5, read)->data.count == 6 &&
          !memcmp(RESULT(c, 5, read)->data.data, "ab\0\0\0\0", 6));
    const struct node_stat *st = &RESULT(c, 7, stat)->stat;
    CHECK(string_is(st->name, "g") && st->mtime == 42 && st->size == 6);

    // All or nothing.
    node_build_create(&c->b, 1, 3, "h", NODE_KIND_FILE, true);
    node_build_setstat(&c->b, 2, "h", nullptr, &zero);
    FAILS(c, NODE_ERROR_EXISTS, 1);
    node_build_setstat(&c->b, 2, "x", nullptr, &huge);
    FAILS(c, NODE_ERROR_NO_SPACE, 0);
    node_build_stat(&c->b, 2, NODE_FIELDS_NAME | NODE_FIELDS_SIZE);
    OK(c);
    CHECK(string_is(RESULT(c, 0, stat)->stat.name, "g") && RESULT(c, 0, stat)->stat.size == 6);

    node_build_setstat(&c->b, 1, nullptr, nullptr, &zero);
    FAILS(c, NODE_ERROR_IS_DIRECTORY, 0);
    rig_down();
}

// The sizes of other kinds, and attributes.
static void attributes(void)
{
    rig_up();
    struct treenode *root = build();
    struct client *c = attach(root, ALL, 0);
    static const uint64_t zero = 0, one = 1;
    static const int64_t mtime = 1;
    node_build_walk(&c->b, 0, 1, "ctl");
    node_build_walk(&c->b, 0, 2, "dev");
    node_build_walk(&c->b, 0, 3, "status");
    node_build_walk(&c->b, 0, 4, "bin");
    node_build_setstat(&c->b, 1, nullptr, nullptr, &zero); // open for writing truncates
    node_build_setstat(&c->b, 2, nullptr, nullptr, &zero);
    OK(c);
    node_build_setstat(&c->b, 1, nullptr, nullptr, &one);
    FAILS(c, NODE_ERROR_UNSUPPORTED, 0);
    node_build_setstat(&c->b, 3, nullptr, nullptr, &zero);
    FAILS(c, NODE_ERROR_UNSUPPORTED, 0);
    node_build_setstat(&c->b, 4, nullptr, nullptr, &zero);
    FAILS(c, NODE_ERROR_IS_DIRECTORY, 0);
    node_build_setstat(&c->b, 1, nullptr, &mtime, nullptr);
    FAILS(c, NODE_ERROR_DENIED, 0);
    node_build_setstat(&c->b, 1, "x", nullptr, nullptr);
    FAILS(c, NODE_ERROR_DENIED, 0);

    static const struct node_value_integer seven = {7};
    static const struct node_value_boolean yes = {true};
    static const struct node_value_text words = {{3, "hey"}};
    static const struct node_value_data bytes = {{2, (const uint8_t *)"\0\1"}};
    static const struct node_value v[] = {{.tag = NODE_VALUE_INTEGER, .integer = &seven},
                                          {.tag = NODE_VALUE_BOOLEAN, .boolean = &yes},
                                          {.tag = NODE_VALUE_TEXT, .text = &words},
                                          {.tag = NODE_VALUE_DATA, .data = &bytes}};
    CHECK(nodetree_set_attribute(nodetree_at(rig.tree, "/status"), "unit", &v[2]) == NODE_OK);
    node_build_setattr(&c->b, 3, "unit", &v[0]); // the server's are only read
    FAILS(c, NODE_ERROR_DENIED, 0);
    node_build_delattr(&c->b, 3, "unit");
    FAILS(c, NODE_ERROR_DENIED, 0);
    node_build_stat(&c->b, 3, NODE_FIELDS_ATTRIBUTES);
    OK(c);
    CHECK(RESULT(c, 0, stat)->stat.attributes.count == 1);

    node_build_walk(&c->b, 0, 5, "tmp");
    node_build_create(&c->b, 5, 6, "f", NODE_KIND_FILE, true);
    node_build_setattr(&c->b, 6, "i", &v[0]);
    node_build_setattr(&c->b, 6, "b", &v[1]);
    node_build_setattr(&c->b, 6, "t", &v[0]);
    node_build_setattr(&c->b, 6, "t", &v[2]); // replaced
    node_build_setattr(&c->b, 6, "d", &v[3]);
    node_build_delattr(&c->b, 6, "b");
    node_build_stat(&c->b, 6, NODE_FIELDS_ATTRIBUTES);
    OK(c);
    const struct node_attribute_vector *a = &RESULT(c, 8, stat)->stat.attributes;
    CHECK(a->count == 3 && string_is(a->data[0].name, "i") && a->data[0].value.integer->value == 7);
    CHECK(string_is(a->data[1].name, "t") && string_is(a->data[1].value.text->value, "hey"));
    CHECK(a->data[2].value.tag == NODE_VALUE_DATA && a->data[2].value.data->value.count == 2 &&
          !memcmp(a->data[2].value.data->value.data, "\0\1", 2));
    node_build_delattr(&c->b, 6, "b");
    FAILS(c, NODE_ERROR_NOT_FOUND, 0);
    node_build_setattr(&c->b, 6, "", &v[0]);
    FAILS(c, NODE_ERROR_BAD_NAME, 0);

    // At most 1024.
    for (unsigned i = 3; i < NODE_MAX_ATTRIBUTES;) {
        static char names[NODE_MAX_OPS][8];
        for (unsigned k = 0; k < NODE_MAX_OPS && i < NODE_MAX_ATTRIBUTES; k++, i++) {
            snprintf(names[k], sizeof names[k], "a%u", i);
            node_build_setattr(&c->b, 6, names[k], &v[0]);
        }
        OK(c);
    }
    node_build_setattr(&c->b, 6, "one more", &v[0]);
    FAILS(c, NODE_ERROR_NO_SPACE, 0);
    node_build_setattr(&c->b, 6, "i", &v[1]); // replacing is no more
    OK(c);
    node_build_stat(&c->b, 6, NODE_FIELDS_ATTRIBUTES);
    OK(c);
    CHECK(RESULT(c, 0, stat)->stat.attributes.count == NODE_MAX_ATTRIBUTES);
    // Attributes too big for one message: stat and readdir give what fits.
    static uint8_t blob[30000];
    static const struct node_value_data large = {{sizeof blob, blob}};
    static const struct node_value big = {.tag = NODE_VALUE_DATA, .data = &large};
    node_build_create(&c->b, 5, 7, "g", NODE_KIND_FILE, true);
    node_build_setattr(&c->b, 7, "x", &big);
    OK(c);
    node_build_setattr(&c->b, 7, "y", &big);
    OK(c);
    node_build_setattr(&c->b, 7, "z", &big);
    OK(c);
    node_build_stat(&c->b, 7, NODE_FIELDS_ATTRIBUTES);
    OK(c);
    uint64_t given = RESULT(c, 0, stat)->stat.attributes.count;
    CHECK(given && given < 3);
    node_build_walk(&c->b, 0, 8, "tmp");
    node_build_remove(&c->b, 6);
    OK(c);
    node_build_readdir(&c->b, 8, 0, 10, NODE_FIELDS_ATTRIBUTES);
    OK(c);
    CHECK(RESULT(c, 0, readdir)->entries.count);
    rig_down();
}

static void client_limits(void)
{
    rig_up();
    struct treenode *root = nodetree_root(rig.tree);
    CHECK(nodetree_add_client_dir(root, "t", &(struct nodetree_limits){8, 3, 100}));
    CHECK(nodetree_add_client_dir(root, "deep", &(struct nodetree_limits){0, 99, 0}));
    struct client *c = attach(root, ALL, 0);
    node_build_walk(&c->b, 0, 1, "t");
    node_build_create(&c->b, 1, 2, "1", NODE_KIND_DIRECTORY, true);
    node_build_create(&c->b, 2, 3, "2", NODE_KIND_DIRECTORY, true);
    node_build_create(&c->b, 3, 4, "3", NODE_KIND_DIRECTORY, true);
    OK(c);
    node_build_create(&c->b, 4, 5, "4", NODE_KIND_FILE, true);
    FAILS(c, NODE_ERROR_NO_SPACE, 0); // too deep
    node_build_create(&c->b, 1, 5, "m", NODE_KIND_DIRECTORY, true);
    node_build_rename(&c->b, 2, 5, "1", false); // its subtree would be too
    FAILS(c, NODE_ERROR_NO_SPACE, 1);
    node_build_create(&c->b, 1, 6, "f", NODE_KIND_FILE, true);
    static uint8_t data[101];
    node_build_write(&c->b, 6, 0, data, 101, 0);
    FAILS(c, NODE_ERROR_NO_SPACE, 1); // the file's limit
    node_build_write(&c->b, 6, 0, data, 100, 0);
    static const uint64_t more = 101;
    node_build_setstat(&c->b, 6, nullptr, nullptr, &more);
    FAILS(c, NODE_ERROR_NO_SPACE, 1);
    node_build_create(&c->b, 1, 7, "g", NODE_KIND_FILE, true);
    node_build_create(&c->b, 1, 8, "h", NODE_KIND_FILE, true);
    node_build_create(&c->b, 1, 9, "i", NODE_KIND_FILE, true);
    node_build_create(&c->b, 1, 10, "j", NODE_KIND_FILE, true);
    FAILS(c, NODE_ERROR_NO_SPACE, 3); // eight nodes: 1, 2, 3, m, f, g, h, i
    node_build_remove(&c->b, 9);
    node_build_create(&c->b, 1, 11, "j", NODE_KIND_FILE, true);
    OK(c);

    // The depth of a client's directory is never more than 32.
    node_build_walk(&c->b, 0, 20, "deep");
    OK(c);
    for (unsigned i = 0; i < 32; i++) {
        node_build_create(&c->b, 20, 20, "d", NODE_KIND_DIRECTORY, true);
        OK(c);
    }
    node_build_create(&c->b, 20, 20, "d", NODE_KIND_DIRECTORY, true);
    FAILS(c, NODE_ERROR_NO_SPACE, 0);
    nodetree_remove(nodetree_at(rig.tree, "/deep"));
    node_build_stat(&c->b, 20, 0);
    FAILS(c, NODE_ERROR_NOT_FOUND, 0);
    rig_down();
}

static void fid_limit(void)
{
    rig_up();
    struct client *c = attach(nodetree_root(rig.tree), ALL, 0);
    uint32_t fid = 1;
    while (fid < NODETREE_MAX_FIDS) {
        for (unsigned k = 0; k < NODE_MAX_OPS && fid < NODETREE_MAX_FIDS; k++)
            node_build_walk(&c->b, 0, fid++, "");
        OK(c);
    }
    node_build_walk(&c->b, 0, fid, "");
    FAILS(c, NODE_ERROR_NO_SPACE, 0);
    node_build_clunk(&c->b, 7);
    node_build_walk(&c->b, 0, fid, "");
    OK(c);
    rig_down();
}

static void batches(void)
{
    rig_up();
    struct treenode *root = build();
    static uint8_t big[NODE_MAX_IO];
    CHECK(nodetree_add_bytes(root, "big", big, sizeof big, sizeof big));
    struct client *c = attach(root, ALL, 0);

    // More than 32 ops: none runs.
    static struct node_op ops[NODE_MAX_OPS + 1];
    static const struct node_op_walk walk = {0, 1, {0, nullptr}};
    for (unsigned i = 0; i <= NODE_MAX_OPS; i++)
        ops[i] = (struct node_op){.tag = NODE_OP_WALK, .walk = &walk};
    const struct node_batch_reply *got;
    CHECK(node_batch(&c->client, &(struct node_batch_request){{NODE_MAX_OPS + 1, ops}}, &c->reply,
                     &got, FOREVER) == 0);
    CHECK(got->failure && got->failure->code == NODE_ERROR_TOO_MANY_OPS && !got->failure->index &&
          !got->results.count);
    node_build_stat(&c->b, 1, 0);
    FAILS(c, NODE_ERROR_INVALID, 0);
    // The builder says so without sending.
    for (unsigned i = 0; i <= NODE_MAX_OPS; i++)
        node_build_stat(&c->b, 0, 0);
    CHECK(go(c) == -(int32_t)VX_LIMIT);
    for (unsigned i = 0; i <= NODE_BUILDER_NAMES / 16; i++)
        node_build_walk(&c->b, 0, 1, "a/a/a/a/a/a/a/a/a/a/a/a/a/a/a/a");
    CHECK(go(c) == -(int32_t)VX_LIMIT);
    // No operations: no results.
    OK(c);
    CHECK(!c->got->results.count);

    // A reply that would not fit one message fails the op before it runs.
    node_build_walk(&c->b, 0, 1, "big");
    node_build_read(&c->b, 1, 0, NODE_MAX_IO, 0);
    node_build_read(&c->b, 1, 0, NODE_MAX_IO, 0);
    FAILS(c, NODE_ERROR_INVALID, 2);
    node_build_walk(&c->b, 0, 2, "dev");
    node_build_read(&c->b, 1, 0, NODE_MAX_IO, 0);
    device_reads = 0;
    static uint8_t fill[NODE_MAX_IO];
    CHECK(nodetree_add_bytes(root, "fill", fill, NODE_MAX_IO - 1000, 0));
    node_build_walk(&c->b, 0, 3, "fill");
    node_build_read(&c->b, 3, 0, NODE_MAX_IO, 0);
    for (unsigned i = 0; i < 26; i++)
        node_build_read(&c->b, 2, 0, 8, 0);
    int32_t e = go(c);
    CHECK(e == NODE_ERROR_INVALID);
    CHECK(device_reads == c->got->results.count - 4); // the one that did not fit never ran
    CHECK(c->reply.size <= WIRE_MAX);

    // A session whose reply room is small.
    struct client *d = attach(root, ALL, 256);
    node_build_walk(&d->b, 0, 1, "big");
    node_build_read(&d->b, 1, 0, 64, 0);
    OK(d);
    node_build_read(&d->b, 1, 0, 200, 0);
    FAILS(d, NODE_ERROR_INVALID, 0);
    node_build_walk(&d->b, 0, 2, "tmp");
    node_build_create(&d->b, 2, 3, "a", NODE_KIND_FILE, true);
    node_build_create(&d->b, 2, 4, "b", NODE_KIND_FILE, true);
    node_build_create(&d->b, 2, 5, "c", NODE_KIND_FILE, true);
    node_build_create(&d->b, 2, 6, "d", NODE_KIND_FILE, true);
    node_build_create(&d->b, 2, 7, "e", NODE_KIND_FILE, true);
    CHECK(go(d) == NODE_ERROR_INVALID && d->reply.size <= 256);
    char name[8];
    snprintf(name, sizeof name, "/tmp/%c", (int)('a' + d->got->results.count - 1));
    CHECK(!nodetree_at(rig.tree, name)); // nor made
    rig_down();
}

static void teardown(void)
{
    rig_up();
    // Far deeper than any stack would take recursion.
    struct treenode *n = nodetree_root(rig.tree);
    struct treenode *top = dir(n, "top");
    n = top;
    for (unsigned i = 0; i < 200000; i++)
        n = dir(n, "d");
    struct client *c = attach(nodetree_root(rig.tree), ALL, 0);
    node_build_walk(&c->b, 0, 1, "top/d/d");
    OK(c);
    nodetree_remove(top);
    node_build_stat(&c->b, 1, 0);
    FAILS(c, NODE_ERROR_NOT_FOUND, 0);
    n = nodetree_root(rig.tree);
    for (unsigned i = 0; i < 100000; i++)
        n = dir(n, "d");
    rig_down();
}

int main(void)
{
    walking();
    rights();
    listing();
    refreshing();
    reading_and_writing();
    creating();
    renaming();
    changing();
    attributes();
    large_attributes();
    reply_checks();
    client_limits();
    fid_limit();
    batches();
    teardown();
    return TEST_RESULT();
}
