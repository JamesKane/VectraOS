// SPDX-License-Identifier: BSD-2-Clause
// Between the files of nodeserve.
#pragma once
#include <node/bulk.h>
#include <nodeserve/nodeserve.h>
#include <rt/string.h>
#include <urt/runtime.h>

void nodeserve_attach_ring(struct nodeserve *n, struct session *s,
                           const struct node_attach_ring_request *request,
                           struct wire_handles *handles,
                           struct node_attach_ring_responder *responder);
