// SPDX-License-Identifier: BSD-2-Clause
// What a pushed program's manifest may ask (M05-2; M05-1 §7: never a node
// file). A pushed program gets nothing it does not name, and may name only the
// log and the network. No I/O.
#pragma once
#include <manifest/manifest.h>

// Null when the launcher may run `program` by this manifest; else why not.
const char *push_manifest_refused(const struct manifest *m, const char *program);
