// SPDX-License-Identifier: BSD-2-Clause
// A NodeTree served to the programs that hold its endpoint's badges (system
// §4.7, §5.1): sessions, held calls and watch events between <node/tree.h>,
// the carriage and the dispatcher. One thread: the dispatcher's.
//
// Who an attach is: the cookie of the badge it came through names a grant
// record (a subtree and rights). A badge without one is refused. The unbadged
// endpoint (cookie 0) is whoever made it, the launcher: it has the whole tree.
// The records are the server's copy of the launcher's table, given to it when
// it starts and before a badge is handed out.
#pragma once
#include <dispatch/dispatch.h>
#include <node/tree.h>

enum {
    NODESERVE_SESSIONS = 64, // unless the config says
    NODESERVE_PER_GRANT = 8, // a badge's sessions: its holder and its children
    NODESERVE_GRANTS = 4096, // records
    NODESERVE_WORDS = 256,   // bytes of a record's words, each with its NUL
    // Bulk rings (system §4.5): each takes a source of the dispatcher's.
    NODESERVE_RINGS = 16,
    NODESERVE_RINGS_PER_SESSION = 4,
};

struct nodeserve_config {
    struct handle self;
    struct handle endpoint; // held with REPLY; stays the caller's
    struct nodetree *tree;  // stays the caller's
    struct dispatcher *dispatcher;
    uint32_t sessions, per_grant; // 0: the defaults
};

struct nodeserve_grant {
    uint64_t cookie;
    uint32_t rights;
    char *path;
    char *words; // each NUL-terminated, one after another; null: none
    uint32_t words_length;
};

struct nodeserve {
    struct session_server carriage;
    struct nodeserve_config config;
    struct session *session;
    // The carriage's source in the dispatcher: a service that must stop
    // answering (M05-1 §4.2) removes it, and adds it again.
    int source;
    struct nodeserve_grant *grant;
    uint32_t grants, grant_capacity;
    struct dispatch_timer flush; // watch events waiting to be posted
    struct nodeserve_ring *ring[NODESERVE_RINGS];
    uint8_t *scratch; // what bulk data passes through; made with the first ring
};

// The heap for nodetree_config: vx_alloc.
extern const struct nodetree_heap nodeserve_heap;

// The tree's and the server's own memory comes from vx_alloc. VX_NO_MEMORY, or
// the dispatcher's refusal.
enum vx_status nodeserve_start(struct nodeserve *n, const struct nodeserve_config *config);
// Ends every session and forgets every grant. The tree is not freed.
void nodeserve_close(struct nodeserve *n);

// Sets the record of a badge's cookie: the node at path ("/" is the root) is
// fid 0 of its sessions, with these rights and no words. Sessions already
// attached are not touched. VX_INVALID for cookie 0 or a cookie with bit 63 set.
enum vx_status nodeserve_grant(struct nodeserve *n, uint64_t cookie, const char *path,
                               uint32_t rights);
// One line of the launcher's to a server (system §5.1), as a ctl write or a
// start argument: "grant COOKIE RIGHTS PATH WORD..." (the badge COOKIE sees PATH
// as its root, and was granted these words) or "revoke COOKIE" (its sessions
// end), RIGHTS letters of "rwcdxa" in the order of node.Rights: read, write,
// create, remove, exec, attach. The words are quoted as textrec writes them.
// NODE_ERROR_UNSUPPORTED: neither verb, the service's own to deal with. The
// caller checks who wrote it: only the endpoint's holder may (a session whose
// grant is 0).
enum node_error nodeserve_command(struct nodeserve *n, const char *text, size_t length);
// The words of the grant a session was made with (system §7.3, a per-client
// service), one at a time: start with *at 0, null at the end. s is usually
// nodetree_caller's. A session with no record (the endpoint's holder, or a badge
// since revoked) or whose record has no words gives null at once. A word is good
// until the next grant or revoke of its record.
const char *nodeserve_word(const struct nodeserve *n, const struct nodetree_session *s, size_t *at);
// True if one of those words is exactly this one.
bool nodeserve_has_word(const struct nodeserve *n, const struct nodetree_session *s,
                        const char *word);
// Forgets the record and ends the sessions made with it.
void nodeserve_revoke(struct nodeserve *n, uint64_t cookie);
