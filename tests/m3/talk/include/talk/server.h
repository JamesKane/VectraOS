// SPDX-License-Identifier: BSD-2-Clause
// The server of talk.idl.
#pragma once
#include <dispatch/dispatch.h>
#include <talk/talk.h>

#define TALK_HELD 8
#define TALK_SESSIONS 4

struct talk_server;

struct talk_waiting {
    struct session_held held; // first: the carriage's gone names it
    struct talk_server *server;
    uint32_t number;
    bool used;
};

struct talk_server {
    struct session_server carriage;
    struct session session[TALK_SESSIONS];
    struct talk_waiting waiting[TALK_HELD];
    struct talk_tally counts;
    struct queue_backlog early; // flushed into the first session
};

void talk_server_init(struct talk_server *t, struct handle self, struct handle endpoint);
// Queues an edge before any session, for the first one.
void talk_server_early(struct talk_server *t, uint32_t number);
