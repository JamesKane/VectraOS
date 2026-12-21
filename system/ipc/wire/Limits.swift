// SPDX-License-Identifier: BSD-3-Clause

/// The most bytes one message may have, header included (Zircon's channel
/// limit, which the transport enforces as well).
public let maxMessageBytes = 65_536

// A handle as Sys numbers it, and how many the transport carries. Hosted,
// Sys has Croi's API (system/sys/host): 32-bit handles, 64 in a channel
// message. Natively a call on an endpoint carries three (abi.h).
#if os(Linux) || os(macOS)
public typealias RawHandle = UInt32
/// The most handles one message may carry.
public let maxMessageHandles = 64
#else
public typealias RawHandle = UInt64
/// The most handles one message may carry.
public let maxMessageHandles = 3
#endif
