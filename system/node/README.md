# Node

The protocol every service serves, and the namespace.

## Node

`system/node/lib` is the Node protocol every service serves (architecture §4)
and `NodeTree`, the helper that publishes an in-memory tree with text
leaves (`status`, `ctl`), memory, streams, and devices, whose bytes the service holds
elsewhere (`device`). A service serves all its channels from one
thread with `IPCDispatcher` (system/ipc/runtime); change the tree from any
thread and watchers hear. A process's `Namespace` (system/node/lib) maps paths
to unions of Node channels, resolved in the client; `SrvBoard` is the
session's `/srv`. idlc's outputs for Node and the board are in
`system/node/idl`. A process reads its namespace from its Startup
(`Startup.swift`: `Namespace(startup)`, D65): PA_NS_DIR handles named in
processargs's names table, which a launcher adds with `mount`.

## Batches

A Node message is a batch (D18, D64): `batch(ops, open:)` runs operations
(`walk`, `stat`, `readdir`, `read`, `write`, `watch`, `create`, `remove`,
a union) in order on a current node that starts at the channel's, and
`walk` and `create` move it. It stops at the first failure, returning the
results before it and which operation failed; with `open`, a batch that
finished hands back a channel to the node it ended at. A walk into a
mounted node hands the rest of the batch to that service, so a path
through a mount is still one call from the client. The client's helpers
(`Client.swift`: `open`, `stat`, `read`, `readText`, `list`, `create`...)
each take a path and make one batch of it.

## Bulk

Past a batch's 32 KiB, a client attaches a ring pair to a node (D67,
`Bulk.swift`): one VMO it makes (a Memory on Athanor), holding an SQ ring, a CQ ring and a data
area, with a doorbell each way (a counter; a Signal on Athanor), handed over with Node's `attach`.
An SQ entry reads or writes a range of the node into or out of a range of
the data area; its CQ entry gives the status and bytes moved. NodeTree
serves it on its dispatcher (watching the doorbell), through the same
code as a batch's reads and writes; `NodeBulkChannel` splits a read or
write of any size into chunks, a slot's worth in flight.

## Memory

A file's contents can be had as a VMO (D71, Node's `memory`, version 3),
as Fuchsia's `GetBackingMemory`: to read or map, never to write, and with
`executable`, to start a process or load a library from, which only a
server whose files may run gives. NodeTree's memory files
(`tree.memory(path, vmo, size:, executable:)`) give their VMO; any other
file a copy that can't run. `Namespace.memory(path, executable:)` asks
for one: a program in /bin (the bootfs service's) starts so.

## wstat

A node can be changed as Plan 9's wstat changes one (D73, Node's
`wstat`, version 4): renamed in its directory, given a time, or a file
cut or grown, each field of `Wstat` given or left nil, all of it done or
none. NodeTree lets a client rename and time the nodes it made and size
the files it may write. `Namespace.wstat(path, change)` asks; the
shell's touch, mv and cp use it.

Names are compared and split as bytes (`NodeIPC.same`, `NodeIPC.names`):
String's `==` and `split` need Unicode tables tier 0 doesn't link.
todhchai's delegated directories (`NodeTree.delegate`) were left behind
until a volume service needs them.

## Names, listings and what clients make

No node is called "." or ".." (`NodeIPC.isValidName`), and no walk takes
either: a path's are resolved by name by its client (`NodeIPC.resolved`,
`Namespace.clean`), so a channel to a subdirectory confines. A listing's cursor is the path of the last entry given (0: the
start), so an entry removed before it moves nothing; a client treats a page
that isn't the last and doesn't move it on as the server's error. What
clients make in a directory a service lets them create in is bounded per
directory: `maxClientNodes` nodes under it, `maxClientDepth` levels,
`maxClientFile` bytes a file, or what the directory asks for (`denied`; a file's length, `invalid`);
`clientNodes(under:)` says how many. Removing and freeing a tree is a loop,
however deep.

## /srv

A post is its poster's Board channel's: only it withdraws it. A post goes
when the posted channel's peer closes, so a restarted service may post its
name again.

## Reconnecting

A namespace member whose channel closed (a launcher's `/svc` mount) gets a
new channel to the service's current instance. What it was asked is asked
again only if that changes nothing (walk, open, stat, read, listing); a
create, remove or write returns the error. A fid the server no longer has
fails as `transport(badHandle)` and leaves the channel as it is.

## Rings

A ring's server copies each SQ entry out and releases its slot before it
handles or answers any, so a completion is never visible before its slot is
free. It maps the client's VMO without `CROI_VM_ALLOW_FAULTS`, so the kernel
refuses a resizable, discardable or pager-backed one: the client could
shrink or discard it, or never supply its pages, under the server.

## Tests

`swift test` runs `tests/` hosted; `user/test/swift/NodeSuite.swift` runs Node over
the kernel in a boot. `tests/native` is the same check as a tier 1 program
(`node-test-t1`, `cmake/Tier1.cmake`).

## Streams

A file whose bytes come and go, as Plan 9's `/dev/cons` (D84):
`tree.stream(path, NodeStream(take:write:opened:closed:))`. A read
takes what is there; with nothing there, the server holds the call
(`IPCDeferral`) until the service calls `tree.ready(node)`, and an empty
read is the stream's end. Only a read that begins a batch at the
channel's own node waits (an opened file's); one after walks answers
with what is there. `StreamTests` checks both, and a held reader that
closes.
