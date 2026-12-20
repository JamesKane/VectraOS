# Man pages that still describe Croi (audit, 2026-12-19)

Checked against the `athanor` worktree (`/Users/jkane/Projects/OS/VectraOS-athanor`,
`man/` as of commit 2f66979a) and its code in `kernel-athanor/`. Nothing here
is edited; the pages live on that branch. Line numbers are that tree's.

What Athanor has instead of Croi's concepts: no ports, channels, VMOs,
VMARs, jobs, koids or `croi.*` options. It has domains, leases, memory,
signals and IPC (`man/2/ath-*`). The launcher's tree is the process list
(`/svc/launcher/<service>/{status,args,ctl}`); there is no proc(4), devmgr,
kbdfs, mouse or time service. Radharc reads the keyboard and pointer itself.
The kernel's command line options are `athanor.panic=`, `athanor.panic.reset=`
and `athanor.watchdog=`. The Athanor-era pages (the `ath-*` pages in
`man/2`, `man/7/{panic,release,watchdog}`) are right about this.
`man/1/{cat,cp,ls,mkdir,mv,rm,touch,ps,kill,reboot,poweroff,date,start}`
and `man/4/{blkd,bootfs,taisced}` had no hits.

## A. Pages with no Athanor counterpart (whole page)

Fix for each: remove from `man/` when the exit run lands, or mark as not on
Athanor. `vx man --check` needs a decision either way.

| Page | What is wrong | Fix |
|---|---|---|
| `man/4/proc` | proc retired (scope §12.6); no `/proc/<pid>/*`, `/proc/cpu`, `/proc/memory`. | Delete; point readers to launcher(4) and ps(1). |
| `man/4/kbdfs` | Retired; Radharc's input does `/dev/kbd`, `/dev/cons`, `/dev/consctl`. Line 10 mounts `/proc`. | Delete; move the keymap and layout text into radharc(4) if still true. |
| `man/4/mouse` | Retired (line 9 `/dev` after kbdfs, line 34 devmgr's `mousein`). | Delete, as above. |
| `man/4/time` | No `timed`; the loader hands over UEFI `GetTime`, `Clock.realtime` adds the counter. Lines 3, 16, 20, 38-47 are about devmgr, CMOS ports 0x70/0x71 and rx8900/p1. Page was edited in the Athanor era but still describes the service. | Rewrite to the handoff-word clock and date(1). |
| `man/4/ramdisk` | Retired; a second virtio-blk is the fixture. | Delete. |
| `man/4/terminal`, `man/1/terminal` | Croi's pty/kbdfs multiplexer, not ported; `vt` replaced it. `terminal(4)` files (`cons`, `consctl`, `wctl`) do not exist. | Delete both; keep vt(1). |
| `man/1/drive` | Needs `/svc/mouse`, `/svc/kbdfs`, `/svc/windows`, `/proc` (lines 15-17, 77, 85). Not ported. | Delete or rewrite when a driver for the input exists. |
| `man/1/dd`, `man/1/send`, `man/1/man`, `man/1/rcport` | Not ported (scope §12.5, 3b: `man` is not ported). Check each. | Delete or mark, per owner's decision. |
| `man/8/devmgr` | devmgr waived. | Delete or mark "not on Athanor". |
| `man/8/power` | Needs devmgr, CPPC, SCMI, thermal zones; Sky1 only. | Delete or mark. |
| `man/8/crashd`, `man/6/crash`, `man/6/crashlog` | crashd is not ported; the launcher records faults (`/svc/launcher/crash`, 32 in memory). `crashlog` describes `croi.halt_on_panic`, `croi.panic=warmboot`, devmgr quiesce. | Rewrite to the launcher's crash node, and to man/7/panic's record; delete the rest. |
| `man/6/driver` | devmgr matches `driver.manifest` files; none on Athanor. | Delete or mark. |
| `man/6/firmware` | devmgr's `/lib/firmware`. | Delete or mark. |
| `man/6/ndb`, `man/8/ndb`, `man/4/ip`, `man/4/9gate`, `man/4/swarm`, `man/4/factotum` (Noise parts) | Net, 9gate, swarm and Noise are waived. | Mark as not on Athanor. |
| `man/4/chords`, `man/4/minimal-hot`, `man/4/master-stack`, `man/4/video-soft`, `man/4/audio` | Services not on Athanor. Check each. | Mark or delete. |
| `man/3/*` (all drivers) | Croi's driver pages; no Athanor driver is bound through devmgr. Only virtio-blk, input, console and PCI exist. | Keep only those four, rewritten to their programs. |
| `man/8/{board-test,gpu-test,vk-cts,vkmark,glmark2,vulkan-test,vulkan-present,vpu-test,npu-test,audio-test,audio-service-test,loinnir-test,kit-gpu-test,gl-test,video-test,usb-test,sd-test,dt-test,desktop-memory,wedge,restart}` | Tests of waived parts or of Croi. | Delete or mark. |
| `man/2/*` except `ath-*`, `auxv`, and pages for the libc | 104 pages of Croi calls (channel, port, vmo, vmar, job, futex, bti, exception, debuglog, counter ...). | Delete as `ath-*` cover the calls; `vx man --check` already requires one per `ATH_CALL_*`. |
| `man/5/*` | Check: `radharc-*`, `node`, `launch-clients`, `terminal-surface`, `auth-*`, `display-*`, `audio-lease`, `gpu-*`, `i2c-bus`, `spi-bus`, `srv-board`, `vxm`, `9p`. Several name channels (see B). | Review page by page; the GPU, audio, i2c, spi, srv-board ones go. |

## B. Line-level text in pages that stay

| Page | Line | What is wrong | Suggested fix |
|---|---|---|---|
| `man/1/log` | 5 | Keyword `debuglog`; the log is the console's text file (`kprint`). | Drop the keyword. |
| `man/1/sleep` | 23 | Example writes `/proc/trace/ctl`; trace is at `/svc/launcher/trace/ctl` (trace(8)). | Use the launcher's path, or the `trace` command. |
| `man/1/rc` | 3 | `src` names `shell/rc/native` files; check they are what builds. | Verify, fix. |
| `man/1/rc` | 77, 445 | "starts it in a job of its own": no jobs. | Say domain, or that the launcher's tree lists it. |
| `man/1/rc` | 79, 414 | Notes come "through proc(4)"; kill(1) posts via proc. kill(1) now goes through the launcher's `ctl`. | Name the launcher. |
| `man/1/rc` | 412, 455 | kbdfs(4) posts `interrupt`; the console's shell is "the `shell` service on kbdfs's `/dev/cons`". | Say who serves `/dev/cons` on Athanor (console, linkd's terminal). |
| `man/1/rc` | 453 | "or the debuglog alone ... and a job to start programs in". | Rewrite to what rc is given. |
| `man/1/rc` | 492 | SEE ALSO lists man(1) and terminal(1). | Drop. |
| `man/1/vt` | 21, 25, 37, 43, 50 | Raw mode via `/dev/consctl`, `wctl`, terminal(1)'s first window, kbdfs(4), terminal(4). The Athanor vt is rc in a window over a `dev/cons` node with a line discipline. | Rewrite from `kernel-athanor/user/programs/vt`. |
| `man/1/cpu` | 21, 24, 46 | Handshake through factotum's `proto=noise-ik`; Athanor's link is in the clear. SEE ALSO has noise(2), gate(2), factotum(4), terminal(1). | Say the link is clear on Athanor; fix SEE ALSO. |
| `man/1/plumb` | 5, 10, 18, 27 | "port" is the plumber's own word: correct. SEE ALSO terminal(1) (line 40) is not. | Drop terminal(1). |
| `man/1/vx-update` | 25, 64 | Names `croi/` paths: still true (names kept), but see exit note. | Leave; revisit if the ESP names change. |
| `man/1/vx-trace` | 36, 41, 53 | "a recording on croi", "`procs` (proc(4))". `procs` is the launcher's. | Say the launcher; drop proc(4). |
| `man/1/*` vx-* pages | | `vx-bench`, `vx-icount`, `vx-mutate`, `vx-npu`, `vx-remote`, `vx-install`, `vx-reload`, `vx-shaders`, `vx-hardware` target Croi images, the Sky1 or waived parts. | Check each against `tools/vx`. |
| `man/4/about` | 20 | Example kernel `croi (arm64)`; the program says `VectraOS on Athanor`. | Change the example. |
| `man/4/about` | 22-24, 53-54, 66-71, 81 | Cores from devmgr's `cpus`, GPU from `/mnt/devmgr`, memory from proc's `memory`, `mount /proc proc`, `mount /mnt/devmgr devmgr`. | Rewrite to the sources the Athanor About reads. |
| `man/4/console` | 22, 26, 40, 46, 64, 70 | "kbdfs(4) writes what is typed"; the `debuglog` resource and its doorbell; "each channel opened". | Rewrite to the console's `kprint` and the log ring the kernel gives it. |
| `man/4/deskbar` | 32, 44, 58, 85, 91, 95 | Gauges read `/proc/cpu` and proc's samples; `mount /proc proc`. Athanor's gauges read empty. | Say so, drop proc(4). |
| `man/4/fatfs` | 33 | "A file's channel keeps no size of its own": Node's word is "open file" or "fid". Minor. | Reword. |
| `man/4/guide` | 25, 43 | Says it listens on the plumber's `man` port, then (line 43) that it does not. Contradiction. | Make one true. |
| `man/4/inspector` | 15, 22, 30, 45-61, 70, 79-81 | Lists "every process proc(4) serves", reads `/proc/<pid>/status`, `/svc/devmgr/about`, `use devmgr`, `/proc/<pid>/jobs`; ends a process by `/proc/<pid>/ctl`. On Athanor it lists the launcher's services. | Rewrite to the launcher's tree and `ctl`. |
| `man/4/intro` | 10 | Check the words ("a process reaches the services granted at `/svc/<name>`") still fit. | Verify. |
| `man/4/launcher` | 34 | Names `trace/procs` as kernel sampler: Athanor's own, right. | None. |
| `man/4/plumber` | 71, 74, 77 | "Each channel open on a port" (channel as open file), says the plumber starts no programs (true) yet lines 62-64 describe `client` starting APP, and line 74 says `plumb client` starts the program. Contradiction. | Say the start rule is refused, in one place. |
| `man/4/preferences` | 27 | "kbdfs(4) takes the layout"; Radharc does. | Say Radharc. |
| `man/4/radharc` | 19, 25, 97, 205-208, 337-339, 352 | devmgr's `/dev/display<n>`, GPU, Venus, loinnir, mali; reads kbdfs's `/dev/kbd` and mouse's `/dev/mouse`; `mount /dev kbdfs`, `use devmgr optional`; "a kbdfs that restarts"; windows are "a channel of its own". Radharc on Athanor draws on the boot framebuffer and reads virtio input itself. Also line 35: reopening `/dev/kbd`. | Rewrite those lines; keep the window and workspace text. |
| `man/4/radharc` | 30, 163 | "images ... in a VMO", "read only handle to its pages". | Say Memory. |
| `man/4/tracker` | 44, 49, 52, 74 | "fs for a confined capability handle", `Chooser` channel, the plumber rules; Athanor's Tracker has one folder window, no chooser, no plumber routing yet. | State what is built. |
| `man/4/notices` | 82 | SEE ALSO terminal(4). | Drop. |
| `man/6/bootfs` | 14 | Check: `\croi\bootfs.img` is kept (names stay). | None. |
| `man/6/crash` | 27, 69, 82 | Crash reasons include `policy-error` with `-channel-full`; `[registers]` "as the console printed them"; SEE ALSO crashd, proc. | Rewrite from the launcher's crash node. |
| `man/6/linkmap` | 3 | `src` names `kernel/include/processargs.h`, `system/ld/lib/Link.swift`: Croi's loader. Athanor has no ld. | Delete or rewrite. |
| `man/6/manifest` | 20, 47, 65-66, 74-92, 103-104, 167 | Directives `resource`, `programs`, `jobs`, `notegroup`, `shutdown`, the `tracing`, `info`, `power`, `iommu` and `msi` ranges, `debuglog`; `devmgr/net` in an error; kbdfs's note group; proc(4)'s. Athanor's manifest has `authority`, `app`, `until`, `commands`, no devmgr. | Rewrite from `kernel-athanor/manifests` and the launcher's parser. |
| `man/6/test` | 22, 44 | `croi.log=debug`; SEE ALSO debuglog(2). | Say how an Athanor test is run (ctests, the console's log). |
| `man/6/trace` | 46, 51, 62, 131, 134, 143 | Kernel "channel records", `channel_id` koids, "ring VMO's koid", "On croi a trace session makes the region and gives the process a VMO", "files leave through the debuglog", "the debuglog drops records". Athanor's trace is Trap function 4 and a Memory the launcher made; the sample kind is 64. | Rewrite from `core/Sample.swift` and man/8/trace. |
| `man/6/wire` | 2, 15, 19, 52, 86-116 | "messages on channels", "64 handles". The wire format is shared, but Athanor's IPC is calls on endpoints with a badge. | Check against `man/2/ath-ipc`; say endpoints. |
| `man/7/intro` | 10 | "A process holds handles". | Say "capabilities" (domain-local table), see `ath-cap`. |
| `man/7/release` | 4, 10 | Mentions `CROI_DEBUG`; that CMake name is still the one in use, so correct. | None. |
| `man/7/panic` | 23 | "the loader's `croi/cmdline`": true while the names stay. | None. |
| `man/8/intro` | 10, 11, 23, 81, 96 | "boots croi, the kernel"; "devmgr(8), one of them, starts the drivers"; the kernel copies ACPI tables for devmgr; SEE ALSO devmgr, power, shell. Also the whole RISC-V devicetree paragraph (lines 15-20): rv64 is waived. | Rewrite; drop rv64 and devmgr. |
| `man/8/launcher` | 10, 16, 20, 27, 32, 38, 69, 71, 79, 87, 95-96, 111, 130 | `croi.log=` options and `LOG=`; "each in a job and a process"; devmgr's drivers and quiesce; "its job's koid"; proc(4)'s `jobs`; `machine` needing devmgr. The page was edited in the Athanor era; these are left. | Rewrite from the launcher's code; there is no `croi.log`. |
| `man/8/shell` | 8, 12, 17, 24, 32-38, 59 | The `shell` service on kbdfs; `notegroup kbdfs`; `mount /dev kbdfs`, `devmgr/dev`, `/proc`. | Retire, or say what Athanor's console shell is. |
| `man/8/cpu` | 20, 32-39, 55-74 | `vx boot --cpu` keys, `/svc/mouse`, `/svc/kbdfs`, devmgr's tree at `/mnt/devmgr`, `cpunote` into `/proc/<pid>/notepg`, `use kbdfs optional`, `mount /dev devmgr/dev`, `/net`, `/proc`. Athanor's link: clear, one session after another, linkd. | Rewrite from `linkd` and `vx cpu --socket`. |
| `man/8/install` | 22, 48, 52, 64-66, 97-124 | `/dev/sd<n>`, sd(3): right; `/dev/cons` prompt path is untested; names `BOOTAA64.EFI` only (amd64 differs). | Check against `user/programs/install`. |
| `man/8/update` | 19, 24-38, 105-168 | Also names `croi/`; `update.commit` and `autocommit` are in the Athanor version. | Leave; confirm lines 19 and 168 agree with fatfs `--boot`. |
| `man/8/reboot`, `man/8/trace` | | Athanor-era; no Croi hits found. | None. |

## Summary

- Pages to delete or mark whole: about 25 of `man/4`, `man/6`, `man/8`, plus
  `man/3` and `man/5` mostly, and `man/2` but `ath-*`.
- Pages needing a rewrite of several lines: `rc`, `vt`, `cpu`, `about`,
  `console`, `deskbar`, `inspector`, `radharc`, `manifest`, `trace`, `intro` (8),
  `launcher` (8), `cpu` (8).
- Two pages contradict themselves: `man/4/guide` (25 and 43) and
  `man/4/plumber` (62-64, 74 and 77).
