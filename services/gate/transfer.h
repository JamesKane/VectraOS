// SPDX-License-Identifier: BSD-2-Clause
// The operations that go on to the launcher (M05-2): push, run and warmboot. push.c does them;
// conn.c keeps the connection.
#pragma once
#include "gate.h"

struct conn;

// ---- conn.c, for push.c ----

// Seals a record onto what waits to be written. False: the connection is gone.
bool conn_record(struct conn *c, enum gw_type type, const void *body, size_t n);
void conn_send(struct conn *c);
// The reply; with a status other than GP_OK it is the last the connection says.
void conn_answer(struct conn *c, enum gp_status status, const char *text);
void conn_last(struct conn *c); // closes once what waits is written
// Room for a record of n bytes among what waits.
bool conn_room(const struct conn *c, size_t n);
// Data from the host comes next: gives the connection this buffer for it.
void conn_expect_data(struct conn *c, uint8_t *buffer, size_t capacity);
void conn_read_more(struct conn *c);
void conn_abort(struct conn *c); // closes at once

// ---- push.c, for conn.c ----

void transfer_request(struct conn *c, enum gc_op op, const struct gw_request *r);
// False: a record this connection may not send now.
bool transfer_data(struct conn *c, const uint8_t *data, size_t n);
bool transfer_end(struct conn *c);
// Whether to read the socket again now.
bool transfer_may_read(const struct conn *c);
void transfer_wrote(struct conn *c);  // what waited has gone
void transfer_closed(struct conn *c); // before the connection goes
