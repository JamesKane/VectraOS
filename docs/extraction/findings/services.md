# Findings: services

Paths are relative to `/Users/jkane/Projects/OS/VectraOS` (read-only original). Nothing was built or run.
"Verified" = both sides read in the source. "Suspected" = one side read, or the consequence inferred.
"Recorded" = the original already notes it (man BUGS, roadmap, decision).

## Security and authority

### F-services-01 — factotum: an empty scope allows every key
- Kind: bug
- What: `guard scope.isEmpty || scope.contains(…)` — a client whose manifest has no `grant factotum` pattern may use any key (services/factotum/lib/Session.swift:76, :91; scope built from grants at lib/Server.swift:138-146). The only pattern grant found in any manifest is shell/terminal/terminal.manifest:17; A grant of only `admin` also leaves the scope empty.
- Consequence: the least-declared client gets the most. Latent: it would reach every signing and unlock key.
- Fix: no grant lines means no keys; keep the rule when new clients are added.
- Owner: no. Confidence: verified.
- Verification (second reading, 2026-12-27): code confirmed; the manifest evidence is **refuted**: rc, cpu, 9gate and swarm all have `grant factotum` lines, and rc cannot request `proto=pass` secrets. Latent, not live (severity low): exposed are `kernel/manifests-test/lock-test` (`admin` only) and any future or volume-installed client with `use factotum` and no grant. The fix stands.

### F-services-02 — factotum creates keys on lookup
- Kind: design mistake
- What: `publicKey` and sessions call `noiseKey/signingKey/unlockKey`, which make a key if none matches (services/factotum/lib/Session.swift:86-96, comment "made if need be").
- Consequence: any client in scope creates unbounded keys with arbitrary attributes; a typo in a pattern silently yields a fresh identity instead of an error.
- Fix: explicit generation (ctl, or first boot for the node's own keys).
- Owner: no. Confidence: verified.

### F-services-03 — factotum's secret storage and step protocol
- Kind: design mistake
- What: passwords and SCRAM secrets are kept in clear; node keys are clear on the volume; other keys vanish at restart (recorded, man/4/factotum). `AuthSession`'s first `feed` carries parameters rather than a peer message (services/factotum/idl/todhchai.auth.AuthSession.api, man/5/auth-authsession; doc).
- Consequence: disk or image disclosure leaks secrets; the protocol is easy to drive wrongly.
- Fix: store SCRAM verifiers; encrypt kept keys with the volume; `start(params)` then `step(peer)`.
- Owner: yes (at-rest policy). Confidence: suspected (ScramServer storage only grepped).

### F-services-04 — lock screen dies permanently after 60 s without the window system
- Kind: bug
- What: `followLock` loops `while misses < 120` with 500 ms sleeps and then returns (services/factotum/Main.swift:185-192).
- Consequence: if radharc is down or slow for a minute, factotum never again watches `lock`, so unlock prompts stop for the rest of the boot.
- Fix: retry for ever with backoff.
- Owner: no. Confidence: verified for the loop; the user-visible effect is suspected.

### F-services-05 — a cpu session trades whole namespaces
- Kind: design mistake
- What: the client serves its entire namespace, root `/`, to the remote node (services/cpu/lib/Client.swift:116-128). The server gives the session its own whole namespace; every session has all of cpu's authority (lib/Server.swift:128-145; man/8/cpu).
- Consequence: a remote node reads and writes the terminal's files, devices and factotum; the capability model ends at the network.
- Fix: export only console, notes, cwd and named directories; build sessions from a narrower session manifest.
- Owner: yes (changes the Plan 9 workflow `/mnt/term/...`). Confidence: verified (client); server authority per doc and manifest.
- Verification (second reading, 2026-12-27): confirmed. That the exported factotum is usable across 9P is unproven: it hands out a channel capability, and rc has no `admin` ctl.

### F-services-06 — three remote front doors, two trust systems
- Kind: two mechanisms
- What: cpu, 9gate and swarm each have their own accept loop, Noise responder, prologue, port (17019, 564, 17020; unlock 17021) and admission rule. cpu admits pinned `lib/cpu/terminal` keys or swarm members with role `terminal` (services/cpu/lib/Server.swift:99-101); 9gate admits `trust` lines or **any** swarm member regardless of role (services/9gate/lib/Service.swift:147-151). D152 records "two lists, kept two ways".
- Consequence: a member with no role can read and write another node's exported `/fs`; each fix must be made three times.
- Fix: one gate service, one trust list, per-service role requirement.
- Owner: yes (Q1). Confidence: verified.

### F-services-07 — two cpu transports, and the insecure one is the one used
- Kind: two mechanisms
- What: `cpu -L` is a clear, unauthenticated serial link (services/cpu/lib/Link.swift); `cpu -R` is Noise over TCP. man/8/cpu: no image runs `cpu -R` (recorded).
- Consequence: the authenticated path is untested on the real system; the two session ends already differ (F-services-09).
- Fix: one session protocol; serial only as a build-flag debug transport for it.
- Owner: no. Confidence: verified.

### F-services-08 — no handshake deadlines and unbounded threads on network input
- Kind: bug
- What: thread per accepted caller with no timeout (services/cpu/lib/Server.swift:88; 9gate/lib/Service.swift:147); thread per blocking 9P request (9gate/lib/Export.swift:149-152, lib/Workers.swift:62). Recorded only for the unlock answerer (man/4/swarm).
- Consequence: an unauthenticated LAN host can pin threads and mappings (about 19 of 8192 per session) until the node fails.
- Fix: handshake deadline, per-source and global limits, bounded in-flight requests.
- Owner: no. Confidence: verified (absence of deadlines in code read); resource figures unverified.

### F-services-15 — export security rests on path strings
- Kind: design mistake
- What: fids are paths re-opened from the namespace; `ctl` of the file system is hidden by a filter on the string (`serves`, services/9gate/lib/Export.swift:481-486).
- Consequence: a bind or a different export root can expose what the filter meant to hide; a rename by someone else retargets or breaks fids.
- Fix: export a granted directory handle; walk handles; serve a ctl-free subtree.
- Owner: no. Confidence: verified (mechanism); no exploit demonstrated.

### F-services-16 — any member can rewrite the swarm
- Kind: design mistake (recorded, man/4/swarm)
- What: the swarm file is the trust root and any member may push a new one; it has no version or signature.
- Consequence: one compromised member removes or adds nodes everywhere; old files can be replayed.
- Fix: signed file with a monotonically increasing serial.
- Owner: yes (Q2). Confidence: verified.

### F-services-18 — unlock: network presence is the whole secret, and bootstrap may be circular
- Kind: design mistake
- What: the answerer is unauthenticated and unlimited (man/4/swarm; services/swarm/lib/Unlock.swift). The node's identity is kept by factotum on `/data` (services/factotum/factotum.manifest:20), and swarm mounts `fs/volume` non-optionally (swarm.manifest:19), while unlocking that volume is what swarm helps with.
- Consequence: a thief on the same LAN unlocks a stolen disk; a node with an encrypted volume may lack what it needs to ask. Rate and key rotation are absent.
- Fix: opt-in per volume, limits, rotation; keep unlock's needs off the volume and its service free of volume mounts.
- Owner: yes (Q4). Confidence: verified (answerer); suspected (circularity — man/4/swarm says the asker has no identity until open, which may be by design).

### F-services-24 — /net conversations have no owner and /net has no scopes
- Kind: design mistake
- What: conversations are numbered 0..31 in a shared tree; any holder of `/net` opens any `N/data` or writes `N/ctl` (services/net/ip/IP.swift, conversation publishing; table at :102, :248-250). There are no per-client grants. Plan 9 relies on file owners; the node protocol has none.
- Consequence: any networked program can read or inject another's traffic, or listen on any port.
- Fix: conversation owned by the opening channel; `dial`/`listen`/`inspect`/`admin` grants.
- Owner: yes (Q11). Confidence: verified.

### F-services-26 — DNS cache poisoning: no bailiwick check, sequential ports
- Kind: bug
- What: the resolver caches every answer record under its own owner name with no bailiwick check (services/ndb/lib/Resolver.swift:136-150); UDP and TCP source ports are sequential from 49152 (services/net/lib/UDP.swift:35, :71-72; lib/TCP.swift:236-237).
- Consequence: a malicious or forged reply to one query can install records for any name.
- Fix: cache only the question's name and CNAME chain; random ports.
- Owner: no. Confidence: verified.
- Verification (second reading, 2026-12-27): confirmed. An off-path forger still has to guess the 16-bit query ID; the quality of its source was not checked.

### F-services-35 — injection and screen-takeover files are not separately granted
- Kind: design mistake
- What: whoever has the service's tree can write `kbin`/`kbdin`, `mousein`, `time/ctl`, or call `console/handoff` (services/kbdfs/Main.swift:96-112; mouse/Main.swift; time/Main.swift:39-44; console/Main.swift:455).
- Consequence: keystroke and pointer injection, clock changes, screen capture of the log, by any program that needed only to read.
- Fix: one grantable tree per authority.
- Owner: no. Confidence: verified for the services; which programs actually hold each mount was not audited (suspected).

### F-services-36 — plumber is a confused deputy
- Kind: design mistake (partly recorded, man/4/plumber)
- What: any holder of `/mnt/plumb` may append rules (never removable) that start apps with the plumber's `launcher start`, and may open any port; per-reader queues are unbounded (services/plumber/lib/Plumber.swift:153 appends, only `held` is capped at :158; Main.swift `rules` write).
- Consequence: privilege escalation by rule, eavesdropping on ports, memory growth from a reader that stops reading. Appended rules cannot override built-ins (first match wins).
- Fix: separate `send`, `read PORT`, `rules` grants; bounded queues; user rules file searched first.
- Owner: no. Confidence: verified.

### F-services-39 — anyone with /svc/power can power the machine off
- Kind: bug
- What: `ctl` accepts `test-zone T CRIT`; a zone at or above critical powers off (services/power/Main.swift:130-134, :285, :298-300). The test hook ships in the normal service.
- Consequence: `echo test-zone 100 50 >/svc/power/ctl` shuts the machine down.
- Fix: test builds only, or a separate `test` grant.
- Owner: no. Confidence: verified.
- Verification (second reading, 2026-12-27): confirmed. Severity low: holders found are cpu (so remote sessions), board-test and a volume app granted `power`; a cpu session can already rewrite the ESP.

### F-services-40 — power mounts all of devmgr's /dev
- Kind: design mistake
- What: services/power/power.manifest:12-13 (`use devmgr`, `mount /dev devmgr/dev`); it needs `cpus`, `thermal`, the SCMI ctl and clock/supply ctls. audio.manifest does the same for one audio device.
- Consequence: least privilege lost; a bug in either reaches every device.
- Fix: grant the named files.
- Owner: no. Confidence: verified.

## Reliability

### F-services-09 — `cpu -R` never tells the terminal the exit status
- Kind: bug / two mechanisms
- What: the serial link writes `dev/exit` (services/cpu/lib/Link.swift:91); the TCP server waits and hangs up without writing it (lib/Server.swift:142-147). The client cannot return a status (recorded in man BUGS).
- Consequence: scripts cannot use a remote command's result.
- Fix: one session end, always carrying the status.
- Owner: no. Confidence: verified.

### F-services-10 — note forwarding to a cpu session never fires
- Kind: dead or unfinished
- What: `startRc` returns a `CpuProgram` with `wait` only, no `note` (services/cpu/Main.swift:45); the server's `forwardNotes` path (lib/Server.swift:144) therefore does nothing; the serial path has rc read the notes file itself.
- Consequence: an interrupt over `cpu -R` relies on nothing.
- Fix: one interrupt path, tested over the real transport.
- Owner: no. Confidence: verified for node builds; effect of rc's own reading over TCP not checked.

### F-services-11 — 9gate listeners never come back, and cannot be re-added
- Kind: bug
- What: `serveCalls` returns on the first announce or listen failure, leaving the entry `failed:` (services/9gate/lib/Service.swift:131-145); `listen` for the same address then throws `exists` (:121-123). cpu and swarm use `listenForGood`; 9gate does not. A failed `import` name likewise stays taken (:164-165).
- Consequence: after `net` restarts, file export is gone until 9gate is restarted.
- Fix: desired-state reconciliation; removable entries.
- Owner: no. Confidence: verified.

### F-services-12 — swarm asks 9gate to listen only once
- Kind: bug
- What: `exporting` is latched true after a successful `listen tcp!*!564` (services/swarm/lib/Swarm.swift:164-170) and never re-checked. Roles are only ever added (man/4/swarm, recorded). man/4/swarm:32 promises re-announcement for swarm's own ports only.
- Consequence: after 9gate restarts, a `file` node exports nothing.
- Fix: reconcile against gate's status.
- Owner: no. Confidence: verified.

### F-services-13 — a dead peer hangs an import for ever; mounts don't reconnect
- Kind: design mistake
- What: the 9P client has no request deadline (none found in services/9gate/lib/Client.swift, Import.swift), TCP has no keepalive (recorded, man/4/ip), and a finished connection leaves the import `ready` with its mount in place (services/9gate/lib/Service.swift:180-187 has no end handler). D100 covers only local service mounts.
- Consequence: processes blocked on `/n/NAME`; recovery needs a 9gate restart, which drops every import.
- Fix: keepalive, deadlines, `lost` state and redial.
- Owner: no. Confidence: verified (absence in files read).

### F-services-14 — no way to cancel a held call
- Kind: design mistake (recorded in code)
- What: `Tflush` waits for the flushed request to finish (services/9gate/lib/Export.swift:294-302, "BUGS"); the node protocol has no cancel.
- Consequence: an interrupted read of a remote console blocks a thread and the client's flush indefinitely; contrary to 9P.
- Fix: cancel in the node protocol; flush uses it.
- Owner: no. Confidence: verified.

### F-services-17 — the swarm file is rewritten in place
- Kind: bug
- What: `keep()` writes at offset 0 then truncates (services/swarm/lib/Swarm.swift:116-130). factotum's node keys are written likewise (services/factotum/Main.swift:82).
- Consequence: a crash between leaves a mixed file in the trust root. A push larger than one node write may also be applied piecemeal (suspected).
- Fix: write new, sync, rename.
- Owner: no. Confidence: verified (non-atomic); piecemeal apply suspected.

### F-services-22 — any ctl write during a TCP connect is taken as the connect
- Kind: bug
- What: `control` checks `c.state == .connecting` before reading the verb (services/net/ip/IP.swift:379-393).
- Consequence: `hangup` cannot abort a connect; another writer's command is reported successful without being run.
- Fix: match the held call by identity; parse every write.
- Owner: no. Confidence: verified (code path); not run.

### F-services-23 — no path MTU discovery while sending DF
- Kind: bug
- What: IPv4 sets DF (services/net/lib/IPv4.swift:115) and ignores every ICMP type but echo request (:143); IPv6 has no Packet Too Big case (lib/IPv6.swift:361-366). No reassembly either.
- Consequence: connections over a smaller-MTU path (tunnel, PPPoE) stall; UDP senders never learn a port is unreachable.
- Fix: handle unreachable and too-big; adjust MSS.
- Owner: no. Confidence: verified.

### F-services-27 — neighbour, lease and interface lifecycle gaps
- Kind: design mistake
- What: resolved neighbours are freed after 120 s without re-probe (services/net/lib/Neighbors.swift:13, :168); `linkCameUp` acts only while still acquiring (lib/DHCP.swift:66); no loopback (recorded); only `/net/ether0`.
- Consequence: periodic first-packet delay; a lease kept after moving networks; local services unreachable without a NIC.
- Fix: RFC 4861 states, INIT-REBOOT on link up, loopback, N interfaces.
- Owner: no. Confidence: verified (timer), suspected (lease behaviour).

### F-services-42 — writers to `/svc/audio/new` are never woken
- Kind: bug
- What: `svc.ready` signals only the `audio` node (services/audio/Main.swift:229; `new` registered at :201 and its node discarded). Waiters are per node (system/node/lib/Stream.swift:115-118).
- Consequence: a `new` stream that fills its queue (any file longer than ~370 ms written fast) blocks for good.
- Fix: signal both nodes; better, make waiters belong to the stream.
- Owner: no. Confidence: verified by reading both sides; not run.
- Verification (second reading, 2026-12-27): confirmed. The queue threshold is max(64 KiB, about 375 ms). The native test writes under it, so cannot catch this.

### F-services-45 — no common rule for what survives a restart
- Kind: design mistake
- What: plumber rules, factotum keys, 9gate trust/listeners/imports are lost (recorded in man BUGS); net exits when its device goes (services/net/Main.swift) and everything built on it must notice by itself (see 11, 12).
- Consequence: every restart is a partial outage with service-specific recovery.
- Fix: declare kept/rebuilt/lost per service; device loss is a state.
- Owner: no. Confidence: verified.

## Contradictions, false promises, dead code

### F-services-19 — `announce addr!port` ignores the address
- Kind: design mistake (recorded, man/4/9gate)
- What: `parsePort` validates then discards it (services/net/ip/IP.swift:628-636). 9gate's plain listener must check the address itself after answering.
- Consequence: a service meant for one address is open on all.
- Fix: honour it.
- Owner: no. Confidence: verified.

### F-services-20 — ctl verbs accepted that do nothing
- Kind: contradiction
- What: `keepalive ttl tos ignoreadvice bind` return success (services/net/ip/IP.swift:462-464). docs/review.md asks for honour-or-refuse.
- Consequence: callers believe a setting took effect.
- Fix: implement or refuse.
- Owner: no. Confidence: verified.

### F-services-21 — /net advertises 32 conversations, the stack holds 16
- Kind: contradiction
- What: `IP.conversations = 32` (services/net/ip/IP.swift:46) against `tcpConnections: 16` (services/net/Main.swift:153) and `udpEndpoints = 16` (lib/Stack.swift:90-91). The 16 TCP slots also serve listeners and TIME-WAIT.
- Consequence: failures at half the visible limit.
- Fix: one constant; larger tables.
- Owner: no. Confidence: verified.

### F-services-25 — one lock and wake-everything in net
- Kind: design mistake
- What: one lock covers stack and conversations (services/net/ip/IP.swift:9, :100); after each event `settleLocked` (:189-220) walks all conversations and marks them ready; frames are copied through `[[UInt8]]` queues.
- Consequence: cost grows with connections per packet; ordering workarounds in comments; net's main thread is the busiest (docs/roadmap.md, recorded).
- Fix: single owner, per-conversation events, ring views.
- Owner: no. Confidence: verified (structure); performance effect suspected.

### F-services-28 — unused shared-ring TCP API and stale comments
- Kind: dead or unfinished
- What: `tcpShareRings` has no caller (services/net/lib/TCP.swift:303-304); header says "no keepalives (SSH has its own)" (:25) though D77 removed SSH.
- Consequence: misleading design signals.
- Fix: don't carry over.
- Owner: no. Confidence: verified.

### F-services-29 — `ipifc/0/status` reports invented values
- Kind: design mistake
- What: constants such as `sendra 0 recvra 1 … maxraint 600000` (services/net/ip/Files.swift:40-42).
- Consequence: diagnostics lie.
- Fix: report real values only.
- Owner: no. Confidence: verified (only the first line read for constants).

### F-services-30 — two data roots, database frozen in the image, stale page
- Kind: two mechanisms / doc drift
- What: swarm mounts the volume at `/data` (swarm.manifest:19; path at lib/Swarm.swift:53), cs and factotum at `/var/data` (cs.manifest:15, factotum.manifest:20). Local ndb files are in bootfs (recorded, man/6/ndb). man/6/ndb:94 says "Athanor has no network stack", which the net service contradicts.
- Consequence: the same file has two names; adding a host needs a new image.
- Fix: `/data` only; writable local ndb.
- Owner: no. Confidence: verified.

### F-services-32 — Delete "posts interrupt", but nothing happens
- Kind: dead or unfinished / doc drift
- What: kbdfs passes `interrupt: {}` (services/kbdfs/Main.swift:53) while its manifest says Delete posts to its note group and mounts `/proc` for it. man/4/proc:101: no outside notes. Also no Ctl-Alt-Del, no `c` repeat (recorded).
- Consequence: the console cannot interrupt a program; an unused mount.
- Fix: build group notes or drop the claim and the mount.
- Owner: no. Confidence: verified.

### F-services-33 — keyboard processing waits for the screen
- Kind: design mistake
- What: echo and `cons` writes do a synchronous call to the console on the single dispatcher thread, echo while holding the keyboard lock (services/kbdfs/Main.swift:30-42, :53, :71, :98).
- Consequence: a stalled console freezes input, including the keys needed to recover.
- Fix: bounded output queue on its own fiber.
- Owner: no. Confidence: verified.

### F-services-34 — the log ring is too small for a log
- Kind: design mistake (partly recorded, man/4/console)
- What: 512 slots of 64 bytes with 40 bytes of text, no severity or program; readers poll every 100 ms (services/console/lib/LogRing.swift:8-13; console/Main.swift:360).
- Consequence: early lines lost; ten wakeups a second against a zero-wakeup budget.
- Fix: larger structured records with a wake object (kernel document).
- Owner: no. Confidence: verified.

### F-services-37 — /proc is a fraction of D79 and served by the launcher
- Kind: contradiction / doc drift
- What: D79 promises a proc service with `ns fd wait stop start`; D191 says proc gains `Broken` and `regs`. Built: the launcher serves it (system/launch/native/Proc.swift), passes no `registers` to `ProcHost`, posts only `kill`, reports 0 for system and real time and priorities, reuses numbers. man/4/proc BUGS records most. No scoping: any holder may kill any non-hardware service.
- Consequence: documents describe a system that isn't there; `regs` is always empty.
- Fix: specify what the launcher serves; scope grants.
- Owner: yes (Q8). Confidence: verified.

### F-services-38 — crash design (D191) and code disagree; crashd does not exist
- Kind: contradiction / dead or unfinished
- What: D191: a `crashd` service holds the faulting process 30 s, posts a notice, publishes the kernel's panic record. Built: the launcher records (system/launch/native/Crash.swift) using services/crashd/lib; no hold or notice call is there, so `holdSeconds`/`maxHeld` (services/crashd/lib/CrashPolicy.swift:16-17) are unused; man/6/crashlog:33-34 says the kernel doesn't write the form and crashd is in no image. Records loaded from the volume carry `cause: nil` (Crash.swift:105-113), so merging does not span boots. docs/roadmap.md:878 still says "Done … crashd holds".
- Consequence: a reader of the decision or roadmap expects a debugger hold and kernel records.
- Fix: decide Q5; one writer; delete the rest.
- Owner: yes. Confidence: verified.

### F-services-41 — power policy is all-or-nothing
- Kind: dead or unfinished (recorded, man/8/power:67-71)
- What: no idle governor, all CPUs step together, `_PSD` unused, the kernel is not told of a step.
- Consequence: idle power wasted; admitted budgets silently shrink when throttled.
- Fix: per-domain steps; report the scale to the kernel; governor later.
- Owner: yes (Q9). Confidence: verified (doc + policy code).

### F-services-43 — audio's deadline exists only in the roadmap
- Kind: contradiction
- What: docs/roadmap.md:411-413 says the service mixes "on an admitted deadline"; man/4/audio:84 says the mixing thread has none; status prints `profile none`. Also no volume, capture, device choice or stream identity (recorded).
- Consequence: underruns under load.
- Fix: reserve a period; add volume.
- Owner: no. Confidence: verified.

### F-services-44 — board-test is a monolith that has never run on the board
- Kind: dead or unfinished (recorded, man/8/board-test:63-65)
- What: 661 lines testing every device; no image has it beside a GPU driver; nothing restarts the machine if it hangs.
- Consequence: the acceptance test proves nothing about the hardware it was written for.
- Fix: small independent checks with deadlines and a watchdog.
- Owner: no. Confidence: verified (doc).

## Clock and shared code

### F-services-31 — the clock is only roughly right
- Kind: dead or unfinished (recorded, man/4/time)
- What: whole-second setting (services/time/Main.swift `step`), no NTP, firmware time trusted; the status read shares the lock held during driver reads (:49, :74).
- Consequence: certificate checks and build timestamps depend on firmware; a hung RTC driver blocks `status`.
- Fix: SNTP, sub-second set, separate lock.
- Owner: yes (NTP, Q7). Confidence: verified.

### F-services-46 — string and quoting workarounds repeated per service
- Kind: language workaround
- What: Embedded Swift lacks Unicode comparison, so services define their own `same(a, b)`, `==`, `holds`, `words`; several quoting writers and two parsers exist (docs/roadmap.md:954, recorded), plus plumber's `startLine`.
- Consequence: duplicated code and divergent quoting rules.
- Fix: one byte-string and tokeniser library; `Str` equality in Vestra is assumed, not checked in SPEC.
- Owner: no. Confidence: verified.

## Not covered
- Not read: services/net/ip Addresses/Wire; ndb DNS.swift, Message.swift, Queries.swift, Local.swift and the database files; 9gate p9/Dir.swift and most of p9/Fcall.swift; factotum Scram.swift (grepped only) and generated protocol files; kbdfs Keymap layouts after `us`; console Font and most of TextGrid/Renderer; plumber Rules/Regex matching; audio Resampler and most of Format; crashd CrashFile (middle part) and victim; board-test/Main.swift beyond its header and function list, and wedge; all test directories.
- Protocol conformance of TCP, 9P2000, DNS, DHCP, Noise and McCallum-Relyea was not checked line by line against the RFCs or papers.
- Decisions D72–D74, D148–D150, D152 (beyond its start), D179–D181, D190, D209, D232 and the git log were not read or only skimmed.
- services/fs, fatfs, bootfs, ramdisk, radharc (other owners); launcher and devmgr except where a service lives in them.
- No finding was reproduced by running anything.
