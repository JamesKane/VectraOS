# D46. Byte streams on the one ring (2026-10-15, decided; amended 2026-10-16)

V1 cut sockets (D21). todhchai uses them for every byte stream: the
floor's stdio (fds 0–2), rc's `pipe()` and its relays for files and
backquotes, and the pty (two per pty). A socket has properties the ring
lacks: several writers (rc and its children share fds 0–2), an end of
input (`set_disposition` write-disabled), and peer death as a signal.
- **The ring's byte-stream mode** (audit §4, D43's "not yet"): a header
  flag, slots carrying a length and bytes, so a writer may put any amount
  and a reader take any amount. RingCheck covers it like the other modes.
- **One writer per ring.** A child gets rings of its own; whoever shares
  a terminal (rc, the pty) relays. stdio is a ring pair the floor maps at
  start, handed over in processargs instead of socket handles.
- **End of input is an end mark** in the stream (a flag on the last slot),
  so EOF is ordered with the data. **Peer death** comes from a channel
  that travels with the rings: its PEER_CLOSED, bound to the reader's
  port, as for every other object.
- **Doorbells are counters** (D43), bound CHANGE to the sleeper's port.
- **Flow control is ring fullness.** The pty's `set_disposition` and its
  WRITABLE watches go.
- **Rejected:** a multi-producer ring (a second protocol to check), and
  bringing sockets back (D21).

**A ring per descriptor (2026-10-16).** A child got one ring pair: stdin,
and stdout with stderr in it, so a program's fd 2 couldn't be told from
its fd 1 and fds above 2 couldn't be given at all (rc dropped them, and
`<{}` had no way to reach a program). Each descriptor a parent gives is
now one ring of its own, one way, in a VMO of its own with its doorbells
and channel: CROI_PA_STDIO's argument carries the fd and the part
(`td_stdio.h`: `td_stdio_arg`, up to 16 descriptors below 64). stderr is
fd 2's ring when given, stdout's otherwise; Sys's ChildStdio gives fds 0
and 1 unless asked for more, so a parent that drains only stdout can't
stall a child on a full stderr. FDIO reads and writes inherited rings by
their numbers, keeps its own files off them, and opens `/dev/fd/N` as
descriptor N; rc gives a child every descriptor its table has and relays
each one. Chosen over passing a file as its own node (Fuchsia's PA_FD):
that is a second kind of inherited descriptor, and tier 0 programs know
only rings.

The pty (2026-10-16) is the parent side of five rings: its terminal's
keys and screen, and its one client's fds 0 to 2, all handed over as
descriptors (Sys's StreamParts). One client, as a ring has one writer:
rc on a pty relays the terminal to its foreground program, from one
reader of its stdin. ^D is an event for a controller that takes it
(Control.takeEnds), as a ring's end can't be taken back.

**On Athanor (2026-12-22).** The same rings, numbers and argument shape,
with Athanor's objects for the rest. Each descriptor's ring is alone in a
Memory. The counters, port and channel become one Signal a side, on which
a descriptor has two bits, and a Doorbell a descriptor on the other side's
Signal: ringing it raises the first bit, and its last handle's close, by
hand or by the domain's end, raises the second, which is peer death. The
maker closes its own copy, or the end is never raised. A pipe has both
ends in one process and needs no Doorbell: it raises the process's own
Signal, and a word says that an end has closed.

**A reader that has gone is Plan 9's (2026-12-22, owner).** The write
raises the note `sys: write on closed pipe` on the writing program itself,
which ends by it unless its note handler takes it; then the write fails.
There is no flag and no variable for it. The note is raised in the floor's
write path, so C, Swift and FDIO programs behave alike, and the text
reaches the parent on the status page. Finding out takes a poll of the
Signal at each write, a kernel entry even when the ring has room: without
it a small write would succeed into a ring nobody reads.

**One stream, one ring for 1 and 2 (2026-12-22, owner).** A ring each
loses the order between a program's stdout and stderr where `>[2=1]` sends
both to one place, which Plan 9, with one open file behind both, keeps. So
where a child's 1 and 2 name the same stream, rc gives it no 2, and the
floor puts its stderr into its stdout's ring, as for any child given none:
one ring, one producer, one relay. Two of rc's own descriptors are the same
stream when they go by the same ring, so 2 is 1 in an rc given no 2 itself,
and the order holds through an rc started by rc. The same stream on
descriptors above 2 still has a ring for each, in no order between them.
