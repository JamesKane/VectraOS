# D208. The accelerator class: sessions as clonable directories, a model container in our own wire format made on the host from the vendor's artifact, jobs on one ring pair over tensor buffers handed over by ownership, one memory budget for the device, and no vendor runtime on the device (accepted by the owner, 2026-12-03; extends D6, D43, D58, D67, D82, D207; keeps D4; the architecture's section 8 gets its first device)

Status: accepted (the owner, 2026-12-03, as written). Built in this slice (`drivers/accel/lib`, `drivers/accel/zhouyi`,
accel(3), vxm(5)), run on the Sky1's NPU by npu-test; the owner confirmed the points
in "For the owner" below, unchanged.

V6f's NPU driver (zhouyi(3)) loads one Compass-compiled ResNet-50 from a fixed path and runs it on a
fixed picture when `model` is written to its `ctl`. The roadmap's V8 names the `/dev/accel`
protocol, `.vxm` artifacts and `vxc`; the owner brought the first of them forward ("start 1": a
class and a job interface, so programs load and run models on the NPU). Architecture section 8
sketches the end state: `/dev/accel/<dev>` with a control node, a `.vxm` that is a TOSA graph in
the IPC wire format, a TOSA executor with a backend for each device class, and tensors on the same
rings as everything else. This decision builds the class and the container that section 8 names,
with the NPU's own program as the first payload and TOSA as the payload kind that comes with
`vxc`.

## What the unit offers

(zhouyi-npu 00 to 03, and `drivers/accel/zhouyi`.) The unit runs jobs: a chain of 128-byte task
control blocks in memory, given to a command pool, ending in an interrupt that the driver matches to
the job's last task. It has one command pool here, so one job runs at a time. Its addresses are
32-bit offsets from a base, so everything it reads is below 2 GiB, and it isn't cache coherent. A
job that never ends is recovered by aborting its pool and destroying it; there is no soft reset
short of the whole unit's, and nothing resets it after a hang. The program a job runs is Arm China's
Compass output: code (`.text`), constant data, a descriptor, weights and tables saying which words
of them hold the address of which buffer (input, output, intermediate, weights).

| The unit | The class |
|---|---|
| A job: a TCB chain on a command pool, dispatched, interrupted when it ends | A job slot on the submit ring, a completion slot on the completion ring |
| The graph's code, constants, descriptor, weights, placed in memory once | A session's model, loaded once from a container, kept until `unload` |
| The graph's input and output buffers: words in the rodata and descriptor that hold their addresses | Tensor buffers of the client's, pinned for the unit; the host writes their addresses into those words before each job |
| An abort: the pool aborted, then destroyed | `abort`, and the abort a failed job gets: the same, and nothing else |

## The decision

1. **A class `accel`, one directory for a device**, in the driver host's tree and bound by devmgr at
   `/dev/accel/N/`, in the shape D207 gave the video class (D82's two parts, a directory for control
   and the one ring for bulk):

   | File | What |
   |---|---|
   | `caps` | Read only text: the backend (`device zhouyi`), the unit's target (`target X2_1204`), its cores, the jobs it runs at once, the artifact kinds it takes (`kind vxm zhouyi X2_1204`) and the sessions open |
   | `status` | Read only text: the device's state as its driver says it, the lines of its loads and jobs, and the class's lines and budgets |
   | `clone` | Reading it opens a session (Plan 9's ether `clone`) and gives its number |
   | `S/ctl` | A session's control lines: `load`, `unload`, `abort`, `close`. A read waits for the next event line (D84): `loaded <inputs> <outputs>`, `unloaded`, `aborted <n>`, `error <code> <text>` |
   | `S/status` | The session's state, its model's tensors (type, size, quantisation), the ring and pool counts, jobs queued and running, the timeline, the budget and the copies counter |
   | `S/model` | A port: the client attaches the model container here (Node's `attach`, D67) |
   | `S/io` | A port: the client attaches its ring pair, its tensor buffers one VMO at a time, and its timeline |

   A session lasts until `close`, which takes its directory away and gives back what it held. The
   driver's own `ctl` stays for what is the unit's alone (`noop`, `probe`); the fixed `model` command
   is gone (one mechanism: a model is loaded through a session).

2. **The model is a port, not a path.** A driver can't read a path in its client's namespace, and
   a model is data of the client's (it may be a file of bootfs, one made by a program, or one
   received over the network). The client attaches the container as a VMO at `S/model` (the file's
   own VMO from `memory()`, with no copy: the host maps it read only) and writes `load`. The host
   builds the model from it and lets the mapping go; the session's state is then `loaded`. A
   container the backend refuses is let go, with an `error` event that says why, and another may be
   attached. The alternative, `load PATH` in ctl, would need a second way for a driver to reach
   files (principle 1) and would tie a model to the driver's namespace.

3. **The artifact is `.vxm`, made on the host from the vendor's file** (the owner's rule, CLAUDE.md:
   "Host tools may use third-party compilers only to produce our artifact formats"). Compass's `.cix`
   is a FlatBuffer around an ELF, the vendor's format, and the device never reads it. `vx npu
   convert` reads it on the host (with the reader the driver used to run on the device, `Zhouyi`'s
   `ZhouyiGraph`) and writes a `.vxm`: one record in the IPC wire format (D6; little-endian, aligned,
   decoded in place; the wire's own bounds checks and zero padding) that names its backend
   (`zhouyi`) and target (`X2_1204`), and carries what the loader needs, already read: the code, the
   constant data, the descriptor, the weights, the static and reuse sections, the parameter and remap
   tables, the subgraphs with their dependencies, and the tensors' types, sizes and quantisation.
   The layout is in vxm(5). Two things the wire format's own limit shapes: a message is at most
   64 KiB, so the record is a fixed-size description (about 600 bytes) and the large parts, the
   sections and the tables, are blobs after it that it names by offset and size, each on 8 bytes; and
   the container is `VXM1`, the record's length and where the blobs start, then the record, then the
   blobs. The record has a **payload kind**: 1 is a Zhouyi program, 2 is reserved for the TOSA graph
   of architecture section 8, which `vxc` will write and a backend's executor will run (V8). The
   Zhouyi backend refuses payload kind 2 with a line that says so; a CPU or GPU backend will take
   kind 2 and refuse kind 1. The conversion is deterministic (the same input gives the same bytes),
   so the board images hold a file with a hash (`vx firmware`'s `derive:npu-model`); the converter
   reads the result back and checks it against the graph, and refuses a model whose tensors can't be
   put in a client's buffer (point 5). It is the one place that knows both formats.

4. **A job is a slot on the one ring** (architecture section 3, D43), a pair for the session's `io`
   port: a submit ring the client fills and a completion ring the host fills, 64-byte slots in the
   wire format's rules (little-endian), the ring pair made by the client in one VMO and attached.
   A submit slot (kind 1: a job) carries the client's tag, and for each of the model's inputs and
   then outputs the index of a buffer of the pool (up to four on each side; unused entries are
   `0xFFFFFFFF`). The completion slot returns the tag, the status (0, or the class's error), the
   run time in microseconds, the fence and the job's number in the session. Several jobs may be
   queued, up to the completion ring's room (a slot is taken only with room reserved for its
   completion); the device runs them one at a time, taking the sessions' queues in turn. A slot the
   host refuses (a buffer outside the pool, one held by an earlier job, one named twice, one smaller
   than its tensor, a session with no model) is answered at once with a completion that says
   `badSlot` and an `error` event, and nothing runs. The doorbells are the ring's: no call while
   both sides are busy.

5. **Tensor buffers are VMOs handed over by ownership** (principle 8, D207): the client makes a VMO,
   attaches it at `S/io` (it joins the pool, in order), and a submit slot gives it to the device
   until the completion gives it back; between, the client doesn't touch it. The host pins each
   buffer when it is attached (`PinnedMemory.pin`: a range below 2 GiB the unit reaches; the
   Zhouyi backend requires the pages to follow each other, and refuses an attach where they don't)
   and never maps it. The unit reads inputs and writes outputs where they are: the host copies
   no byte (`copies`, below). How the unit comes to read them there is the Zhouyi backend's: each
   tensor of the compiled graph lies in a *reuse section* of the work region, and the graph names
   the words of its rodata and descriptor that hold its address (one or several; some point
   *inside* an output, a layer that writes its upper part). Before a job, the host writes into those
   words the buffer's address plus the word's distance into the tensor, under each word's mask (the
   bits outside the mask as the loader placed them); the work region's own copy of the tensor stays
   unused. The loader checks at `load` that every input and output has a word that holds its start
   (`ZhouyiLoader.movable`) and refuses the model if not. **The client makes its VMOs
   write-combining** (D207's rule for the video engine, which isn't coherent either) and the host
   does not check it; a client that doesn't would read stale lines or write ones the unit never
   sees. The class does not offer `alloc` (D207 point 3's other half) in this slice.
   - **The fence** (D58): each session has a timeline, a counter the client makes and attaches,
     which the host adds one to for each job that ends well. A completion carries the value that
     means the job's outputs are in memory (0 for a job that didn't end well). A consumer waits on
     the timeline; the CPU is out of the path.

6. **Error and abort: recovery is abort and destroy** (zhouyi-npu 02 section 2.5.1; the unit has no
   soft reset of its own). A job that does not end in 5 seconds, that the unit reports failed, or that
   the TSM refuses has its pool aborted and destroyed, and its completion says `failed` (3), `timedOut`
   (5) or, where the client asked, `aborted` (4); the model and the session stay, and the next job
   creates the pool again. `abort` in `ctl` raises a flag the job's wait looks at every 2 ms: the
   running job is aborted as above and the queued ones are answered `aborted` at once. `unload` is
   refused while a job runs or is queued; `close` aborts the running job and gives everything back
   once the unit has stopped (the buffers are unpinned and the model's memory freed only then, so the
   unit never reads memory that was given away). A device that does not come back after an abort is
   the board's power cycle, as today (zhouyi(3), BUGS).

7. **One memory budget for the device**, as the owner ruled for the video class (D207): Node names no
   caller to charge, so one account bounds what all sessions hold: a session's own state (64 KiB at
   `clone`), a model's memory (its work region and its weights, charged at `load`) and each tensor
   buffer pinned (its whole size, at attach). `clone`, `load` and an attach fail with `denied` when it
   is spent, and say so in `status` (`memory <used> of <limit>`). The Zhouyi host's is 512 MiB, a
   quarter of the 2 GiB the unit reaches. When Node names a caller the account becomes each client's.

8. **No vendor runtime on the device.** The class takes no `AIPU_*` ioctl (the vendor's kernel
   driver's interface, `armchina_aipu.h`), runs no Compass user-mode runtime and links no vendor
   library: a job is the TCB chain the driver builds from our own container (D4). Programs come only
   from Compass, on the host (the owner's rule); the ISA is never written by us.

## What it replaces

The driver's fixed `model` command and the two firmware files it read (the model and its input):
a program loads the model it has and brings its own input. The `.cix` is no longer in the board
images, which hold the `.vxm` derived from it. It rules out a vendor-shaped interface beside the
ring (an ioctl for each job), a second buffer format for tensors (a "dmabuf" beside the VMO), and a
copy from a client's tensor to the unit's.

## Budgets

Every one is a running check.

- `accel.copies = 0`: bytes the host copies between a client's buffer and the unit. A session counts
  them (none are made) and the device's status carries the sum; npu-test fails a non-zero count.
- `accel.zhouyi.model_load_ms` (limit 5000) and `accel.zhouyi.model_run_us` (limit 5000000), as they
  stood: the model's load and the last job's run, in the session's status; npu-test prints them.
  They are reported, not enforced here (`vx bench`'s board run judges them); the run is the ResNet-50
  of the sample, 2.3 ms on the board.
- `accel.zhouyi.noop_job_us`, `accel.zhouyi.bringup_ms`: unchanged.
- `accel.ring_kicks = 0` in steady state, the ring's own (architecture section 3).

## For the owner: points confirmed (2026-12-03, accepted as written)

1. **The `.vxm` is our container, written on the host from the vendor's file** (point 3), not the
   vendor's `.cix` read on the device. It is the shape CLAUDE.md's rule and architecture section 8
   ask for; its cost is that the vendor's file is read only on the host and a model must be
   converted before it reaches a device. The payload kind leaves room for TOSA (V8) beside it.
2. **The model is attached as a VMO at `S/model`**, not named by a path (point 2).
3. **The tensor buffers are the client's, write-combining and unchecked**, patched into the model's
   address words (point 5), and the class has no `alloc` yet. A contiguous VMO the host makes and
   lends (D207's `alloc`) is the alternative; it would remove the contiguity check at the cost of a
   copy or an allocation per tensor. Today a buffer whose pages the unit can't reach as one range is
   refused at attach; on the board the pins were contiguous and every attach was accepted.
4. **One job runs at a time on the device** (one command pool), the sessions' queues taken in turn,
   with no priorities and no deadline for a client's own limit (the unit's 5 seconds).
5. **The memory budget is the device's**, as D207 (point 7), 512 MiB for the NPU.
6. **A second implementation of the port's code.** The video class and this one share a shape (a
   session directory, a ring pair, a pool, a timeline, an account), and `drivers/accel/lib` writes
   its own, for its own slot format, rather than moving D207's code: both libraries are compiled
   into the driver programs as one module, so a shared library would need a module boundary the
   programs don't have. A common "port kit" is worth doing when a third class (the camera's) makes
   the shared part clear; until then the duplication is about 300 lines.

## What this slice builds, and what comes after

Built: the class (`drivers/accel/lib`: `Backend`, `Session`, `Device`, `Slot`, `Client`), its host
tests over a software backend (`drivers/accel/tests`: the files, the load and its refusals, jobs
through the rings, ownership and the refused slots, isolation of sessions, abort and close with a
running job, the budget), the `.vxm` writer and reader (`drivers/accel/zhouyi/lib/Vxm.swift`, tested
against a graph built byte for byte as the compiler lays one out and against the real ResNet-50
where it is cached), `vx npu convert` and the firmware package's derivation, the Zhouyi backend
(`Model.swift`), and npu-test, which runs the ResNet-50 on the board through a session.

After, in order of need: TOSA as payload kind 2 with `vxc` and a CPU executor (V8, the class's
second backend, which the Zhouyi one is checked against only by its top class today); tensor shapes
and names in the container (the compiled graph's descriptors give types and sizes only); a model
with more than four tensors on a side or with dynamic shapes; the lender for tensors the unit
cannot reach in place (`alloc`); jobs with deadlines and priorities once the swarm leases devices
(`/swarm/pool`, D148); and each client's account when Node names its caller.

## Open questions

None for chinese-wall: everything the Zhouyi backend does is already in the specs it was built from
(zhouyi-npu 02) and in Arm China's user-mode driver, read for the graph's layout.

## What the board showed (2026-12-03)

npu-test's session loaded the ResNet-50 container in 9 ms, and two jobs on the client's own write-combining
buffers ended in 2.3 ms each, each naming class 62 with 1000 of 1000 output bytes written and the host copying
none. The pins were contiguous (one IOVA reservation each) and every attach was accepted. Two things the specs
didn't say: the unit writes into the task TCBs it runs, so a second dispatch of the same chain never completes (the
driver aborted it after 5 s). A comparison after each job showed 104 words changed, all in task TCBs (`sp`, `pp`,
the core ID and the TEC ID) and none in the hold TCB, the rodata or the descriptor, and writing the chain again
from the placed copy before each job, as Arm China's runtime does before a rerun, let three jobs end in turn; each job
therefore writes the chain again and patches the tensors' words. And the output's graph words include one inside
the tensor (offset 512), so a tensor moves as a range, every word by its distance.
