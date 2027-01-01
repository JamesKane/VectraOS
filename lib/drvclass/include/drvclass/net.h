// SPDX-License-Identifier: BSD-2-Clause
// The net class (drivers §3.9, §3.10): frames by port sessions. info: the MAC
// address, the longest frame, link up. A receive is completed by the next frame
// with its length; a transmit when the device has taken it.
//
// A link request, with no buffer, says in offset what the client takes the link
// to be (0 down, 1 up) and is completed when it is otherwise, with count what it
// is then. A client has one at a time. A driver that does not report changes
// answers PORT_ERROR_UNSUPPORTED.
#pragma once
#define NET_OP_RECEIVE 1u
#define NET_OP_TRANSMIT 2u
#define NET_OP_LINK 3u
#define NET_FRAME_MIN 60u
#define NET_FRAME_MAX 1514u
#define NET_SEND_NS UINT64_C(5000000000) // a frame not taken in this: reset
