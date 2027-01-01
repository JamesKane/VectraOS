// SPDX-License-Identifier: BSD-2-Clause
// The operations that go to the launcher and to `esp` (M05-1 §3): status's boot
// facts, panic-record, commit, rollback, reboot, update, update-loader, and
// whether a trust list reached the disk. update.c is them; conn.c gives them the
// connection.
#pragma once
#include "gate.h"

// ---- update.c ----

// True if the operation is one of these, and is now being seen to.
bool update_request(struct conn *c, enum gc_op op, const struct gw_request *r);
void update_status(struct conn *c); // ends in conn_status
void update_trust_written(struct conn *c); // answers, and ends gate.alone
// A data record from the host, or its end. False: none was expected.
bool update_data(struct conn *c, const uint8_t *data, size_t n, bool end);
bool update_paused(const struct conn *c); // no room: do not read on
size_t update_read_max(const struct conn *c, size_t otherwise);
void update_drained(struct conn *c); // all that waited has been written
void update_closed(struct conn *c);
void update_esp_gone(void); // the session with esp is about to be dropped

// ---- conn.c ----

unsigned conn_index(const struct conn *c);
void conn_answer(struct conn *c, enum gp_status status, const char *text); // the last word
bool conn_reply(struct conn *c, enum gp_status status, const char *text);
bool conn_record(struct conn *c, enum gw_type type, const void *body, size_t n);
void conn_flush(struct conn *c);
void conn_finish(struct conn *c); // closes once all is written
void conn_buffer(struct conn *c, uint8_t *buffer, size_t capacity); // for what comes next
void conn_read(struct conn *c);                                     // reads on
void conn_status(struct conn *c, const char *boot, size_t boot_n, const char *esp, size_t esp_n);
