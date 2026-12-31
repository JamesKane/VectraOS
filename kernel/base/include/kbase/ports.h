// SPDX-License-Identifier: BSD-2-Clause
// I/O ports (kernel §3.7), amd64's: a lease grants a range to a domain, which
// keeps it until the lease is severed or the domain dies. A grant is an object
// no handle names, held by the domain and hanging from the lease.
#pragma once
#include <kbase/domain.h>
#include <kbase/lease.h>

#define PORTS_BYTES 8192u // a bit a port, set where it is denied, in two frames

struct ioports {
    uint64_t page[2];            // physical
    _Atomic uint64_t generation; // no two contents have the same one
};

void ports_register(void);
// VX_OK, VX_UNSUPPORTED (no ports on this arch), VX_INVALID (empty or past
// 0xffff), VX_NO_RIGHTS (outside the lease, or the kernel's), VX_BUSY (the
// domain has one of them), VX_REVOKED (the domain or the lease ends),
// VX_BUDGET or VX_NO_MEMORY. Returns when every core running the domain sees it.
uint32_t ports_grant(struct account *payer, struct lease *l, struct domain *d, uint64_t base,
                     uint64_t count);
// The domain is being reaped: none of its threads run.
void ports_close(struct domain *d);
