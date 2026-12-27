# Findings: system

Paths are under `/Users/jkane/Projects/OS/VectraOS`. F-system-01..27: wire,
Node, namespace, 9P, launch, fdio. F-system-101 on: libc, ld, TLS, trace, guide,
directives, settings, ndb.

### F-system-01: Three carriages for one wire format
- kind: two mechanisms
- what: endpoint sessions (`system/ipc/runtime`), channels over a hosted kernel (`system/ipc/host`, "frozen"), and C clients from `idlc` that use `channel_call`, which Athanor lacks (man/6/wire BUGS; system/ipc/README.md "The two transports"). Hosted sys and launch backings duplicate alongside. The hosted side allows 64 handles and answers unknown methods -2; native allows 3 and answers -6.
- consequence: tests exercise a transport the product does not use; code is `#if`-forked (Namespace.swift Member, Tree.serve).
- fix: one carriage; host tests fake the endpoint calls; no C IPC.
- needs owner decision: no
- confidence: verified

### F-system-02: Two kinds of open object, five entry points
- kind: two mechanisms
- what: a channel per open node, plus client-numbered fids added for read-only opens (D142); Node v7 has `batch`, `openAhead`, `openFid`, `fidBatch`, `clone` (system/node/lib/Node.swift). Only fs keeps fids; NodeTree, block and imports answer `unsupported` and the client remembers it and falls back (Tree.swift `openFid`, Namespace.swift openFid/`keepsFids`, `direct`). On Athanor `Member.clone` duplicates the capability, so the `clone` method is not used by namespaces there.
- consequence: much client state (direct channel, lost count, clunk queue, promote-fid-to-channel in FDIO) and a per-server feature test.
- fix: fid is the only open object, every server implements it; capabilities only for delegation (design §4.1).
- needs owner decision: yes
- confidence: verified (clone unused on native: verified for namespaces only)

### F-system-03: File operations split between Node and the fs protocol
- kind: two mechanisms
- what: rename is `wstat` name (same directory), fs `Directory.rename` (across), or 9P `Trename`; resize is fs `resize` or Node `wstat` (system/fdio/lib/FDIO.swift `Description.resize`); sync, and setting attributes that Node `stat` reports, exist only in fs (D73, D151). Imports must emulate fs protocol (services/9gate/lib/ImportFs.swift).
- consequence: rename/truncate/fsync work only where a server speaks a second protocol; two error enums to map.
- fix: rename, sync, setattr are Node ops; fs protocol keeps queries and indexes only.
- needs owner decision: no
- confidence: verified

### F-system-04: Compatibility machinery with nobody to be compatible with
- kind: design mistake
- what: `@since` versions, per-protocol baselines, `idlc` compatibility check (system/ipc/idl/Baseline.swift), "v1 promises are permanent" (principles 16). The system ships whole; apps built for another build are refused outright (D202, launcher(8)).
- consequence: build steps and rules that slow protocol change.
- fix: drop; exchange a schema hash at attach and refuse a mismatch.
- needs owner decision: yes
- confidence: verified

### F-system-05: Three ways to survive a restart
- kind: two mechanisms
- what: (a) D100 forwarder trees plus `PA_NS_RECONNECT` (system/launch/lib/Launcher.swift `forwarders`, `point`; system/node/lib/Namespace.swift `reconnect`); (b) native: the launcher keeps each service's endpoint and a session carries the service epoch, so `Member` just duplicates its capability and ignores the forwarder (Namespace.swift `#if VECTRAOS` init and `reconnectLocked`); a whole-tree mount is the endpoint itself (system/launch/native/Backing.swift:367-375); (c) a subpath mount is given the forwarder as the channel, so every operation hops through the launcher, which D100 rejected by name. Plus `/svc` forwarding, `Later.swift` for locked parts, and server-side `Remote` forwarding with a thread per remote (D135).
- consequence: the largest source of launcher and namespace complexity (Launcher.swift 1,567 lines); the launcher is on the data path of subpath mounts; docs describe (a) as the design.
- fix: durable endpoint capability + subpath + re-walk, only (design §5.1); no server-side mounts.
- needs owner decision: yes (how a subpath is confined)
- confidence: verified for the code paths; performance effect suspected

### F-system-06: No way to hand out a read-only view
- kind: design mistake
- what: NodeTree sessions hold (tree, node) with no rights (system/node/lib/Tree.swift `Session`); confinement is by subtree only. manifest(6) BUGS: "no `seal` to limit what a service passes on".
- consequence: any holder of a directory capability can do whatever the server allows any client.
- fix: rights on fids and capabilities, only narrowing.
- needs owner decision: yes
- confidence: verified for NodeTree; fs unverified

### F-system-07: Nothing can be cancelled
- kind: design mistake
- what: D137 removed cancel; `Export` answers Tflush only after the flushed read finishes (services/9gate/lib/Export.swift `.tflush`, gate(2) BUGS), which violates what Tflush is for; calls have no time limit on Athanor (launch/native/Backing.swift:214, :315; launcher(4) BUGS "can hold up a restart"); a blocked call is not interrupted by a note (note(2) BUGS); D84 made held reads normal.
- consequence: ^C on a remote read, a hung service, or a dropped link can wedge clients and supervisor.
- fix: cancel in the wire format and in Node; default deadline on control calls.
- needs owner decision: yes (mechanism)
- confidence: verified

### F-system-08: Whether a read waits depends on its position in a batch
- kind: design mistake
- what: only a read that is op 0 on the channel's own node waits (D84; Tree.swift `run` case `.read`, `i == 0, !ahead, at === node`). Any other stream read returns what is there, which may be nothing, while an empty read also means end of stream.
- consequence: `walk; read` of a console or pipe looks like EOF.
- fix: explicit `wait` flag; `wouldBlock` distinct from EOF.
- needs owner decision: no
- confidence: verified

### F-system-09: Watches, seq and qid paths are silently per instance
- kind: bug
- what: reconnect replaces a member's channel but nothing re-registers watches; `seq` and qid paths restart in a new instance (Tree.swift `seq`, Namespace.swift `use`).
- consequence: watchers stop hearing with no error; `since` and qid caches can match unrelated things.
- fix: `stale` to watchers, client re-watches and reports `overflow`; qid compared with epoch.
- needs owner decision: no
- confidence: suspected

### F-system-10: A namespace's intermediate directories don't exist
- kind: design mistake
- what: `/` and `/svc` cannot be opened; exports cannot attach there; cpu(1) works around it (gate(2) BUGS). `list` synthesizes entries but `open` resolves only mounted prefixes (Namespace.swift `resolve`).
- fix: the namespace serves synthetic directories.
- needs owner decision: no
- confidence: verified

### F-system-11: fdio rename is not atomic
- kind: bug
- what: removes the target, then renames (system/fdio/lib/FDIO.swift:953-968; header comment lines 15-16), although 9P2000.vx Trename and fs can replace.
- consequence: the write-temp-then-rename idiom can lose the file.
- fix: Node `rename(replace)` atomic.
- needs owner decision: no
- confidence: verified

### F-system-12: A batch's reply is not bounded to one message
- kind: bug
- what: up to 32 ops, each read up to 32 KiB (Node.swift limits; Tree.swift `read`), but a message is 64 KiB. Effects of earlier ops happen before encoding fails.
- fix: account reply size per op before running it.
- needs owner decision: no
- confidence: suspected (no aggregate check seen in Tree.swift)

### F-system-13: Ring write-behind can lose a failure
- kind: design mistake
- what: a failed write is reported at a later call; a caller that never calls again loses it (man/2/nodefile BUGS).
- fix: linear file object whose `finish` must be called.
- needs owner decision: no
- confidence: verified

### F-system-14: The written wire spec is stale; limits drift
- kind: doc drift
- what: docs/wire-format.md (declared "the definition") says 64 handles, `channel_call`, unknown method -2, and describes no carriage; man/6/wire says 3, sessions, -6. It lists D6's cancel history. node(5) says 1024 unread changes; native cap is 48 (system/node/lib/Changes.swift). D100 says an in-flight call is sent again; code resends only idempotent ones (Namespace.swift `use`), which is the right behaviour. D99 refers to a `readyTimeout` that does not exist.
- fix: one normative spec file, limits generated from the constants.
- needs owner decision: no
- confidence: verified

### F-system-15: Several program loaders and start paths
- kind: two mechanisms
- what: `Spawn.load` by bootfs name (system/sys/api/Spawn.swift), `user/lib/loader` (D124), launcher's own loading of bootfs, volume and pushed programs (launch/lib/Launcher.swift `beginClaimed`), `posix_spawn` and rc each finding programs.
- consequence: behaviour differs by who started you (stdio, libraries, launcher registration).
- fix: one `start(Memory, Startup)`.
- needs owner decision: no
- confidence: verified that they exist; `user/lib/loader` not read

### F-system-16: bootfs's description contradicts D71 on what /bin can run
- kind: contradiction
- what: D71: "rc starts what its namespace holds: a program is a file whose server gives memory to run". man/4/bootfs: only `lib/` gives runnable memory, other files are refused `denied`. spawn(2) takes the boot image from Startup.
- consequence: unclear whether the namespace or the boot image decides what runs.
- fix: the namespace: the file server issues executable memory for programs and libraries.
- needs owner decision: no
- confidence: suspected (services/bootfs not read)

### F-system-17: Right to start programs = right to make any memory runnable, all or nothing
- kind: design mistake
- what: `programs` grants the boot image plus VMEX (manifest(6), launcher(4)); a program started by rc cannot itself `posix_spawn` (EPERM, man/2/spawn).
- consequence: a shell's children cannot run helpers (make, editors); widening it hands out code generation.
- fix: executable memory from file servers; spawning needs only domain creation.
- needs owner decision: yes
- confidence: verified (docs); kernel side unverified

### F-system-18: Two environments
- kind: contradiction
- what: D81 says the Startup carries no environment list; the launcher puts `LOG=`, floor words and boot words in `startup.environment` (Launcher.swift:624-634), and Startup/StartupBuilder keep `environment`.
- fix: `/env` only.
- needs owner decision: no
- confidence: verified

### F-system-19: posix_spawn gives no stdio and no file actions
- kind: dead or unfinished
- what: child has empty stdin, logs for stdout; `ENOSYS` for actions/attributes; `waitpid(-1)` waits one particular child (man/2/spawn BUGS; fdio/native/Spawn.swift).
- fix: inherit stdio, implement dup/close/open actions, wait-any through one wait set.
- needs owner decision: no
- confidence: verified

### F-system-20: Exit status in three forms
- kind: two mechanisms
- what: domain exit code, exit-string status page (D72), note text left on a task, then translated to 137/139 (fdio/native/Spawn.swift `exitStatus`).
- fix: one exit record on the process handle.
- needs owner decision: no (kernel area must agree)
- confidence: verified

### F-system-21: Notes and interrupt are not delivered on the real kernel
- kind: dead or unfinished
- what: D87 specifies a kernel queue; on Athanor `post` and `diedOf` don't exist, a program receives only notes it raises itself (note(2) BUGS); the launcher has no `notegroup` (manifest(6) BUGS), which is how the console's Delete was to interrupt the shell; proc(4) `note` takes only `kill`.
- consequence: no interrupt of a foreground program (inferred).
- fix: design interrupt delivery with cancel (F-07) before the shell.
- needs owner decision: yes (keep Plan 9 notes: recommended)
- confidence: suspected for the consequence

### F-system-22: A directive per kernel right, most not grantable
- kind: dead or unfinished
- what: manifest(6) documents `jobs tracing info profile gpupriority cpucontrol power iommu msi reload bootdata notegroup resource` and ends: "Athanor's has none of `resource`, ..." while also saying mmio is given to devmgr and radharc/power/devmgr say the rest. A service naming one does not start.
- consequence: the page contradicts itself; features (latch deadlines, /proc/cpu, trace) silently unavailable.
- fix: one `resource NAME` directive backed by one table; every name implemented or absent.
- needs owner decision: no
- confidence: verified on the page; backing code only partly read

### F-system-23: App permissions are writable by whoever can write the volume
- kind: design mistake
- what: `apps/<name>/grants` and `Program:Executable` live beside the app; the mark isn't tied to the bytes (launcher(8) BUGS).
- fix: install records held by the launcher in a tree apps cannot mount, with a program hash.
- needs owner decision: yes
- confidence: verified

### F-system-24: Readiness and calls have no bound
- kind: design mistake
- what: "Ready has no deadline" (system/launch/README.md); a silent service holds its users and the end of boot for ever; `exportTimeout` applies only hosted.
- fix: deadline then kill and apply restart policy; waiting on a locked volume is an explicit exception the server announces.
- needs owner decision: yes
- confidence: verified

### F-system-25: Restart without backoff
- kind: design mistake
- what: immediate restart, 5 in 30 s then dead until a command (Launcher.swift:139-147, :1035).
- consequence: a transient failure (device not yet there) burns all five at once.
- fix: exponential backoff; keep the cap.
- needs owner decision: no
- confidence: verified

### F-system-26: Fixed small ceilings in the supervisor
- kind: design mistake
- what: at most 62 running services watched (one wait-set source per domain; launch/native/Backing.swift:117, launcher(4) BUGS); 496 known programs.
- fix: end notices as messages on the launcher's endpoint (needs a kernel facility).
- needs owner decision: no
- confidence: verified

### F-system-27: System budgets mostly have no running check
- kind: doc drift
- what: docs/performance.md:65,86: no check judges kernel/IPC or spawn-to-main on Athanor; only `services.rss`. Principle 13 says such a budget does not exist.
- fix: checks land with the first implementation of each path.
- needs owner decision: no
- confidence: verified


### F-system-101
- kind: design mistake
- what: about 11k lines of own libc (libm, printf, strtod, pthreads, FILE, locale) built largely for the Swift tier-1 runtime, libc++ and a few ports (system/libc/README.md; D124).
- consequence: a large surface to re-derive before any native program benefits.
- recommended fix: native Vestra programs use no C library; write a thin libc over the native runtime only when a named port needs it.
- needs owner decision: yes
- confidence: verified (size and users); that Vestra needs none of it is inference

### F-system-102
- kind: two mechanisms
- what: file calls are weak ENOENT/EBADF stubs in libc overridden by FDIO's strong ones; FDIO must be statically in every program even with shared libraries, or the stubs win (system/libc/native/files.c:1-60; docs/decisions/D124, "FDIO stays in each program").
- consequence: behaviour depends on link order; silent "no such file".
- recommended fix: one file layer behind the libc's file calls; a program without it fails to link.
- needs owner decision: no
- confidence: verified

### F-system-103
- kind: bug
- what: fprintf/vfprintf on stderr go through stdout's buffered path while fputs/fwrite go to stderr (man/2/stdio BUGS).
- consequence: diagnostics lost or misordered.
- recommended fix: every stdio call routes by stream; test each entry point against both streams.
- needs owner decision: no
- confidence: verified (documented; code not traced)

### F-system-104
- kind: bug
- what: a non-pthread thread whose record allocation fails gets one shared spare record with id 0xFFFFFFFF (system/libc/pthread/lib/Threads.swift, `Record.current`); recursive and error-checking mutexes decide ownership by that id (pthread/lib/Mutex.swift, `lock`).
- consequence: two such threads both "own" a recursive mutex: mutual exclusion is lost under memory pressure; keys are shared too.
- recommended fix: thread id and key storage live in the thread block, allocated with the thread; nothing lazy.
- needs owner decision: no
- confidence: verified
- Verification (second reading, 2026-12-27): confirmed. Severity low: needs two heap failures on non-pthread threads.

### F-system-105
- kind: design mistake
- what: dynamic linking (spawner binding, link map, build-id notes, shared code, dlopen) was added to share the Swift runtime (13 MB per app). Its memory target was missed (27.8 to 30.8 MB), and the real saving came from lazy atlases (docs/decisions/D124). There are two binding paths (spawner and in-process dlopen), dl_iterate_phdr omits dlopened objects, libraries only come from bootfs (man/2/dlfcn BUGS), and open() runs initializers under the loader lock (system/ld/native/Linker.swift `open` -> `bind`), so an initializer calling dlopen/dlsym deadlocks.
- consequence: a subsystem spanning loader, runtime, toolchain and manifests.
- recommended fix: The owner decided on 2026-12-27 that shared libraries and in-process hot reload are in the first version. Keep dynamic linking and in-process reload, fixed: one in-process loader, two-level lookup, no initializers, one registry, executable objects shared by their producer (system §11).
- needs owner decision: decided by the owner 2026-12-27. 
- confidence: verified (deadlock: read from code, assumes Lock is non-recursive)

### F-system-106
- kind: dead or unfinished
- what: system/tls has no user but its tests (grep `import TLS`), against D138's own "crypto kept only with a user"; P-384 and AES-256-GCM missing so common public chains fail (man/2/tls BUGS); no roots shipped.
- consequence: untested against real servers.
- recommended fix: implement with webfs, with P-384 and AES-256-GCM, and test against public endpoints.
- needs owner decision: yes
- confidence: verified

### F-system-107
- kind: design mistake
- what: TLSConfig takes `entropy: [UInt8]` and `now: Int64` from the caller (system/tls/lib/Client.swift `TLSConfig`), guarded by a `precondition(>= 128)`; reusing a config reuses client random and ephemeral keys. Keys are "dropped" by assigning empty arrays, not zeroed.
- consequence: one caller mistake destroys secrecy; secrets linger in heap.
- recommended fix: the handshake draws from a CSPRNG capability and reads a clock itself; secrets in zero-on-drop buffers; test doubles for RFC 8448.
- needs owner decision: no
- confidence: verified

### F-system-108
- kind: bug
- what: the "nothing may follow a key change in the record" check covers only ServerHello and Finished, not KeyUpdate (Client.swift `handshakeMessages`); EncryptedExtensions silently accepts extensions never offered (`encryptedExtensions`); every alert but close_notify is fatal, including user_canceled.
- consequence: RFC 8446 §5.1/§4.2 non-conformance.
- recommended fix: enforce all three; add a negative test per rule.
- needs owner decision: no
- confidence: verified

### F-system-109
- kind: bug
- what: Athanor's sampler writes `counter_hz` = 1e9 and nanosecond times (kernel/kernel/core/Sample.swift `start`, `record`); user writers stamp raw TSC/CNTVCT (system/trace/writer/Trace.swift, c/include/td_trace_cpu.h).
- consequence: kernel and user records cannot be merged into one timeline, the format's stated purpose.
- recommended fix: raw counter ticks everywhere, frequency and start in the header; a test that orders a user mark against a kernel sample.
- needs owner decision: no
- confidence: verified

### F-system-110
- kind: bug
- what: a thread claims one of a fixed number of rings (16 per session region) and never releases it; further threads are marked ringless and their records vanish uncounted; per-thread ring state is never freed (Trace.swift `claimRing`; session/Session.swift `rings = 16`). Also `stop()` clears categories that running processes read once (Session.swift `stop`, writer/native/Region.swift `adopt`).
- consequence: silently incomplete traces; stop doesn't stop.
- recommended fix: reuse rings on thread exit, count refused threads in the header, re-read the mask.
- needs owner decision: no
- confidence: verified

### F-system-111
- kind: bug
- what: `intern` returns 0 both for "table full" and for the first string, which is at offset 0 (system/trace/writer/Trace.swift `intern`).
- consequence: after overflow, records are labelled with an unrelated name.
- recommended fix: id = offset + 1.
- needs owner decision: no
- confidence: verified

### F-system-112
- kind: design mistake
- what: kernel tid = (domain index+1)<<12 | thread&0xfff; user tid = (pid&0xfffff)<<12 | ring claim order with pid 0xF0000+n (Sample.swift `tick`; Trace.swift `claimRing`; man/6/trace BUGS).
- consequence: user and kernel records join only by flow ids, which Athanor doesn't write; >4096 threads alias.
- recommended fix: kernel-assigned (process, thread) ids readable by user space, not packed into 12 bits.
- needs owner decision: no
- confidence: verified

### F-system-113
- kind: dead or unfinished
- what: only the trace test uses TraceSession; nothing on the running system hands a program a trace region, so user zones (including IDL-generated TraceNames, system/ipc/macros/Generator.swift) record nothing. Flows/IPC records are Croi's; Athanor writes samples only (no call-chain frames although the reader and D102 expect them).
- consequence: the instrumentation is paid for and unusable on device.
- recommended fix: the recording service gives regions to programs as they start; one end-to-end boot test with user zones and samples.
- needs owner decision: no
- confidence: verified (grep over system, services, user, tools)

### F-system-114
- kind: doc drift
- what: docs/trace-format.md describes Croi (dead kernel) records, calls and base64-over-console export; man/6/trace mixes both; D102 says proc serves /proc/trace, man/8/trace and system/launch/native/Trace.swift say the launcher's trace/ctl; README still cites `vx trace collect`.
- consequence: three accounts of one feature.
- recommended fix: one format page written from the new code; one recording service; drop the console export.
- needs owner decision: no
- confidence: verified

### F-system-115
- kind: two mechanisms
- what: three text syntaxes and quoting rules: Directives (no quoting, `#` anywhere cuts), ndb (`"..."`, no escapes, cannot hold a quote; `#` only at word start), rc words (`'...'`), with rc splitting implemented twice (system/directives/lib/Directives.swift `quotedWords`, system/ndb/lib/RcWords.swift) and several writers (docs/roadmap.md:954). `ndbQuoted` emits unparseable output for a value containing `"` and space.
- consequence: paths with spaces cannot be written in a manifest; round-trip bugs, including in the trusted prompt's text.
- recommended fix: one lexer with rc quoting, two grammars on it; round-trip property test.
- needs owner decision: no
- confidence: verified

### F-system-116
- kind: design mistake
- what: no settings service: every program writes attributes directly; validation is only on read, `Recent.note` loses updates, followers must watch before reading, and `attr` writes are invisible while a layer is in use (man/2/settings DESCRIPTION, BUGS).
- consequence: each client re-implements consistency.
- recommended fix: one small service as sole writer with snapshot+subscribe.
- needs owner decision: yes (D113 chose no service)
- confidence: verified

### F-system-117
- kind: bug
- what: recorded permission grants are booleans on /data/Settings/Grants; many manifests mount the whole volume at /data (e.g. shell/terminal/terminal.manifest, shell/rc/shell.manifest, shell/tracker/tracker.manifest, sdk/examples/minimal/hot/minimal-hot.manifest), and radharc trusts the attribute (services/radharc/Desk.swift:781).
- consequence: a program with /data can write `Grants:ITSELF.capture true` and skip the trusted prompt (D111).
- recommended fix: grants live where only the granting service can write; negative test that an app's namespace cannot write them.
- needs owner decision: no
- confidence: verified (code path; not reproduced)
- Verification (second reading, 2026-12-27): confirmed: `services/fs/server/Sessions.swift:354` `setAttribute` checks only that the session is writable. The manifest must still declare the gated right. Also (inferred, not exercised): app manifests and install records are on the same volume, so a `/data` writer can plant an app that declares it.

### F-system-118
- kind: design mistake
- what: in-use and trial values are encoded as attribute names `Area:Name:Use:<boot>` / `:Try:<boot>` with a boot id passed through /env (system/settings/lib/Settings.swift `LayerName`, `BootID`); stale ones persist until the next change; programs not started by the launcher cannot see them.
- consequence: every reader, including shell tools, must know the encoding.
- recommended fix: layers are the settings service's in-memory state.
- needs owner decision: no
- confidence: verified

### F-system-119
- kind: language workaround
- what: byte-wise string compare/split helpers copied across Directives, Ndb, Settings, Ld, guide because Embedded Swift String `==` needs Unicode tables (system/ndb/lib/NdbFile.swift `same`; system/ld/lib/Link.swift `index(of:)`).
- consequence: noise and subtle mismatches; none should carry over.
- recommended fix: parsers work on Vestra byte/string views with byte equality; no private helpers.
- needs owner decision: no
- confidence: verified

### F-system-120: text is shared only among one starter's children
- kind: design mistake
- what: each spawner keeps its own filled code objects; "two starters each have a copy" (man/6/linkmap BUGS).
- consequence: memory grows with the number of starters; in-process loads share by a second rule (the file server's memory).
- recommended fix: the producer of executable memory keeps one object per content hash and hands it to all (system §11.6).
- needs owner decision: no. confidence: verified.

### F-system-121: flat global symbol scope with copy relocations
- kind: design mistake
- what: a name resolves to its first definition in load order; the program's definitions and COPY'd library data win (system/ld/lib/Link.swift header; man/6/linkmap). FDIO has to sit in each program to win.
- consequence: meaning depends on load order; a library cannot be replaced without rescanning every binding.
- recommended fix: two-level (library, symbol) lookup, all position independent, no COPY, no interposition (system §11.3).
- later: VectraOS follows Vestra's rule that exactly one image defines an imported symbol, so lookup order does not matter (SPEC §13.3; system §11).
- needs owner decision: no. confidence: verified.

## Not covered

System core (sys, ipc, node, fdio, launch, 9gate):
- Read in part only: launch/lib/Launcher.swift (start, readiness, supervision; rest by declaration comments), Manifest.swift (header), native backing, Later, Standby; node/lib/Tree.swift (serving half), Bulk, File, Stream, Client, Dial; ipc/runtime, idl, model (comments); ipc/macros, c/, wire/ Swift not read; fdio/lib bodies except rename; sys (selected API files; floor/, host/, backend/ not read); 9gate lib and p9 (comments and parts of Export), noise not read.
- Not read: services/bootfs, fs, proc, plumber, cpu; user/lib/loader; shell (rc); all tests; git log; docs/proto aside from 9p2000.vx.md; docs/unported.md and docs/roadmap.md only by keyword; decisions only those cited.
- Kernel side of endpoints, domains, notes and VMEX is taken from man pages.
- Nothing was built or run.

Libraries (libc, ld, TLS, trace, guide, directives, settings, ndb):
- libc: stdio formatter/scanner, strtod, libm, time, getopt, locale, streams, setjmp, tiers beyond the headers; libc tests. man/2 pages for libc only via BUGS sections.
- ld: Dynamic.swift body (header comment only), user/lib/loader (spawner), LdTests.
- tls: DER.swift, the TDCrypto primitives (other area), tests.
- trace: Profile/Export readers beyond the first part, tools/vx trace commands, hosted writer.
- guide: Inline.swift, Render.swift mostly; D86 only skimmed.
- settings: Grants/Recent/Pins implementation and watch helpers (interface from man/2/settings).
- ndb service (services/) and themes, which consume the formats.
- git log was not available/read.
