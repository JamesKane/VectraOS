// SPDX-License-Identifier: BSD-2-Clause
// The two ends of a port (drivers §3.9). Every submission completes exactly
// once, with a status of port.idl's or 0, `gone` if the host ends first; a
// buffer is the device's from submit
// to completion, and is let go only when the engine has said it is done with it.
#pragma once
#include <port/port.h>
#include <session/session.h>

#define PORT_DEPTH 16u  // submissions outstanding in a session
#define PORT_BUFFERS 4u // of a session
#define PORT_PAGES 32u  // of a buffer
#define PORT_CLIENTS 4u
#define PORT_DONE UINT64_C(1) // the bit of done and of kick
// Bits of the client's done that the session raises.
#define PORT_RING UINT64_C(2)
#define PORT_GONE UINT64_C(4) // the host has ended the session, or died

#define PORT_SQ_FORMAT (UINT64_C(0x51535450) | UINT64_C(1) << 32) // "PTSQ" v1
#define PORT_CQ_FORMAT (UINT64_C(0x51435450) | UINT64_C(1) << 32) // "PTCQ" v1

struct port_sqe {
    struct queue_sqe head;
    uint64_t offset;                        // the class's: a sector, for a disk
    uint32_t buffer, buffer_offset, length; // bytes; length 0: no buffer
    uint32_t zero;
};
static_assert(sizeof(struct port_sqe) == 40);

// The rings' memory: submissions at 0, completions at PORT_CQ_AT.
#define PORT_CQ_AT 2048u
#define PORT_RING_BYTES 4096u

// ---- the host ----

struct port_server;

// A submission the host is to carry out, checked: the range lies in the buffer.
struct port_io {
    uint32_t op;
    uint64_t offset;
    uint32_t length;
    // Where the device finds it: the buffer's pieces cut to the range.
    struct vx_segment segment[PORT_PAGES];
    unsigned segments;
    // The same range in the host's memory, where the host maps its buffers.
    uint8_t *at;

    // the kit's
    uint64_t tag;
    unsigned client;
    bool used;
};

struct port_host_ops {
    void (*info)(void *ctx, uint64_t *a, uint64_t *b, uint64_t *c);
    // Makes memory of pages the device reaches and says where. A host that
    // reads or writes it itself maps it and says where in *at. 0 or an error.
    int32_t (*allocate)(void *ctx, uint32_t pages, struct handle *memory,
                        struct vx_segment *segment, unsigned *segments, uint8_t **at);
    // The device is done with it: take it from the device and close it.
    void (*release)(void *ctx, struct handle memory, const struct vx_segment *segment,
                    unsigned segments, uint32_t pages, uint8_t *at);
    // Gives io to the device, to end with port_complete, now or later.
    void (*issue)(void *ctx, struct port_io *io);
    // The client has gone: complete what the host holds and has not given to
    // the device. Null if it holds nothing so.
    void (*cancel)(void *ctx, unsigned client);
    void *ctx;
};

struct port_buffer {
    struct handle memory; // none: free
    uint32_t pages;
    struct vx_segment segment[PORT_PAGES];
    unsigned segments;
    uint8_t *at;
};

struct port_client {
    // The session, null once it has ended: what is in flight is then finished
    // before its buffers go and the place is used again.
    struct session *session;
    bool open, started;
    struct handle rings, kick, done;
    uint8_t *mapped;
    struct ring sq, cq;
    struct port_buffer buffer[PORT_BUFFERS];
    struct port_io io[PORT_DEPTH];
    unsigned flying;
};

struct port_server {
    struct session_server carriage;
    struct session session[PORT_CLIENTS];
    struct port_client client[PORT_CLIENTS];
    const struct port_host_ops *host;
    struct handle self;
    // A client has started: watch its kick, and call port_poll when it is
    // raised. And stop watching. Either may be null.
    void (*watch)(void *ctx, unsigned client, struct handle kick);
    void (*unwatch)(void *ctx, unsigned client);
};

void port_server_init(struct port_server *s, struct handle self, struct handle endpoint,
                      const struct port_host_ops *host);
// Takes what a client has submitted, as far as there is room for it.
void port_poll(struct port_server *s, unsigned client);
// Ends a submission; status 0 or a port_error, count the bytes moved.
void port_complete(struct port_server *s, struct port_io *io, int32_t status, uint32_t count);

// ---- the client ----

struct port {
    struct session_client session;
    struct handle self, done, kick, rings;
    uint8_t *mapped;
    struct ring sq, cq;
    unsigned outstanding;
    // What is owed a completion: how a host that ends is made to have answered.
    struct {
        uint64_t tag;
        bool owed;
    } owed[PORT_DEPTH];
    bool gone;
    struct {
        struct handle memory;
        uint8_t *at;
        uint32_t bytes;
    } buffer[PORT_BUFFERS];
    uint32_t id[PORT_BUFFERS];
    unsigned buffers;
};

// Attaches to the service and starts the rings. 0 or a negated vx_status, or a
// port_error.
int32_t port_open(struct port *p, struct handle self, struct handle service);
void port_close(struct port *p);
int32_t port_info(struct port *p, uint64_t *a, uint64_t *b, uint64_t *c);
// A buffer of pages: its number for submit, and where it is mapped here.
int32_t port_buffer(struct port *p, uint32_t pages, unsigned *number, uint8_t **at);
// False: PORT_DEPTH are outstanding, or the port is broken.
bool port_submit(struct port *p, uint32_t op, uint64_t offset, unsigned number,
                 uint32_t buffer_offset, uint32_t length, uint64_t tag);
// The next completion. False: none yet.
bool port_reap(struct port *p, struct queue_cqe *out);
// Waits until there is a completion, or the deadline.
bool port_wait(struct port *p, struct queue_cqe *out, uint64_t deadline);
