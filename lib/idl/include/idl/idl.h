// SPDX-License-Identifier: BSD-2-Clause
// The interface generator (system §3.5): one interface file in, a C header (types,
// tables, client stubs, server dispatch) and a manual page out. The wire format
// is lib/wire's; vx runs this for a module's `interface` files.
//
//   library node;                 // prefixes every C name
//   import other/file;            // the interface file of a module depended on
//   const MAX = 32;
//   enum Error : i32 { not_found = 1, denied, }
//   bits Rights : u32 { read = 0x1, write = 0x2, }
//   struct Qid { path: u64; kind: Kind; }
//   union Op { walk(from: u32, to: u32); sync; stat: Qid; }  // tags from 1
//   protocol Node {
//       compose Other;
//       call batch(ops: vector<Op>) -> (count: u32) error Error;
//       oneway note(text: string);
//       event changed(seq: u64, name: string);
//   }
//
// Types: bool, u8 to u64, i8 to i64, string, bytes, handle, vector<T>, a name
// declared above, and T? for an optional one.
#pragma once
#include <stddef.h>
#include <stdint.h>

// The text of the interface file of "module/file", which idl_generate frees
// with free(); nullptr if there is none.
typedef char *idl_import_fn(void *ctx, const char *name, size_t *length);

struct idl_options {
    idl_import_fn *import;
    void *ctx;
    // For tests of the collision check; null is idl_ordinal.
    uint64_t (*ordinal)(const char *name);
};

struct idl_output {
    char *header, *manual; // NUL-terminated, the caller's to free
    char library[64];      // the C prefix, which also names the manual page
};

// FNV-1a 64 of "library.Protocol.method" with bit 63 clear (system §3.1).
uint64_t idl_ordinal(const char *name);

// `path` names the file in errors and in the output. False with "path:line: what"
// in error.
bool idl_generate(const struct idl_options *options, const char *path, const char *source,
                  size_t length, struct idl_output *out, char error[static 256]);
