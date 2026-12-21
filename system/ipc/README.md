# IPC protocols

`@IPCLibrary`, idlc, and the wire format's runtime.

## IPC protocols

A library is a Swift file with an `@IPCLibrary` enum holding structs,
enums, unions (enums whose cases carry values, D54) and protocols
(architecture §4, `docs/wire-format.md`); the macro generates each
protocol's client, handler, server and events inside it.
After changing one, regenerate its C header (one per library), its
protocols' pages and baselines, and commit them:

    .build/debug/idlc --c-out DIR --man-out man/5 --baseline DIR FILE    # check
    .build/debug/idlc ... --update-baseline FILE                         # record

`idlc` exits 1 if the change would break a client of the recorded
baseline. A protocol composes others by naming them as it would inherit
(`protocol Directory: NodeIPC.Node`, FIDL's `compose`); for another
library's, pass its file to idlc with `--with system/node/lib/Node.swift`. A
composed client lends its connection for another library's calls:
`dir.node { (c: inout NodeIPC.NodeClient) throws(...) in try c.walk(names) }`.
A public library's structs that other modules build need an explicit
public memberwise `init` (labels as the fields, in order). The test library's outputs live in `system/ipc/tests/{c/generated,docs,baselines}`.

The generated code encodes, decodes and dispatches, and says nothing of what
carries the messages: a client conforms to `IPCClient` and a server to
`IPCServer` (`runtime/Generated.swift`), and each transport extends those
with how one is made and served.

## The two transports

- **`runtime/`, native: sessions on endpoints** (wire(6), "The carriage"). `IPCSession.attach` makes one,
  `PClient(session:)` or `PClient(connect: capability)` calls on it,
  `IPCService.serve` gives each request to a server with the reply token to
  answer it with, and `IPCDispatcher` watches endpoints, signals and timers
  from one thread. `kernel-athanor/tools/build-user.sh` builds it into
  every program that uses IPC.
- **`host/`, for `vx` and the host tests: channels**, over the hosted
  kernel, which has Croi's API (`system/sys/host`). It is frozen: it goes when
  the hosted kernel runs Athanor's objects. `Codec`, `Errors`, `Generated` and `Macros` are
  `runtime/`'s own files. `PClient(connect:)` works here too, so code that
  makes clients that way compiles for both.

`wire/Limits.swift` has the one difference on the wire's side: a handle's
width (`RawHandle`) and how many a message carries.

## The hosted dispatcher

The host's `IPCDispatcher` serves many channels, and watches other objects, from one
thread. Each is bound to its port once, PERSISTENT: a packet comes when a
signal rises, so the dispatcher reads a channel until it would block,
and a watch's handler clears what it was told of. A wakeup takes up to 64
packets, then serves in rounds: one `channel_read` array for every ready
channel, each server handling its message (generated `handle(_:)`), and one
`channel_write` array for every reply and event they sent (the
connection's outbox). `wake`, `unwatch` and `stop` are packets too, so
servers are only touched on the dispatcher's thread.

A client that stops reading is hung up on: before it writes, once in 512
writes to a channel, the dispatcher asks how many messages are unread
(`Channel.pending`), and closes a channel with more than 1024, so the
kernel's limit of 3500, which ends the writer, is not reached; an end it
may not ask about (its client gave it without INSPECT) is closed too. Replies and
events count alike; what a server writes itself (a held reply) is in the
kernel's count but does not prompt a look.

## Tests

`swift test` runs them hosted (`tests/wire`, `tests/macros`, `tests/idl`,
`tests/runtime`, over SysHost). Natively `echod` serves the test library
(`tests/echo`) and `echocall` and `echocount` call it, in every Athanor boot;
`dispatchtest` runs the dispatcher. Tier 0 links no Unicode tables, so
Echo's strings are compared and cased as bytes.
