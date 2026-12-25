---
name: remote-test
description: Run a branch's work on brimstone, the shared Linux machine, through its locked checkout. Use for hardware-assisted Vulkan tests (Venus), when a change touches the GPU, shaders or Vulkan, or when the owner asks for a run there. Everything else, the merge gate's `vx test --changed` on both arches included, runs in QEMU on the Mac.
---

# Testing on brimstone

brimstone is a Linux machine shared with other projects. This Mac builds
and boots both arches and runs idlc, so the merge gate runs here (the
merge-gate skill). brimstone is for **Vulkan on a GPU** (Venus, below),
which needs Linux. "If you don't need hardware assisted Vulkan tests, just
move on based on local QEMU" (the owner, 2026-12-25): a change that
touches no GPU code doesn't wait for brimstone, a busy Mac or not. The
host tests that compare with glibc skip on the Mac and say so; they and
the boot suite run there when the owner asks.

The owner's rules for it:

- **One arch at a time**, builds included, and never two runs side by side
  (2026-12-23, after a run of both arches at once took it down). The
  script and its lock keep to it; don't work around them.
- **Never `/tmp`**: it is memory there. The script sets TMPDIR to the
  checkout's `build/tmp`; name no `/tmp` in a command or a script.
- **No timing.** No `vx bench`, and no judging how long a run took: a gate
  there is pass or fail.

## Running

    .claude/skills/remote-test/brimstone-run.sh BRANCH [COMMAND...]

It pushes the branch, takes the checkout's lock, builds vx, runs COMMAND
there, copies the test logs back, puts the checkout back on main and
releases the lock. Always go through it. An agent once checked out a branch there
without the lock and corrupted another agent's run.

- COMMAND defaults to `.build/debug/vx test --changed amd64 arm64`, one
  arch after the other.
- Run it with `run_in_background`, redirecting to a log in your
  scratchpad. When its completion notification comes, read the log's
  last line, which is always `BRIM EXIT <status>`:
  - a number is the command's exit code;
  - `low-memory`: less than 16 GB was available at the start, or less than
    6 GB was left and the run was ended. It says nothing of the branch.
    Try later; don't lower the limits (`BRIM_START_GB`, `BRIM_FLOOR_GB`);
  - `stopped`: the script was stopped here, and the run there with it;
  - `push-failed`, `no-slot`, `no-workspace` and `low-disk` mean it
    never ran.
- The arch logs (`build/vx/<arch>-test.log` on brimstone) come back into
  `build/vx/brimstone/`. Read them yourself before reporting a pass.
- Name the commit the run was at in your report: the branch's tip when
  you started. If you commit again, the run no longer counts.

Never wait with `until ! pgrep -f ...`: the waiting shell's own command
line matches, so the wait never ends.

## The boot suite there

    brimstone-run.sh BRANCH .claude/skills/remote-test/full-suite.sh [-R REGEX] [ARCH...]

The machine's other load makes boots run out of the time that suits a
quiet one, so `vx test` can fail there on a sound branch. full-suite.sh
gives each boot 600 s and runs one arch at a time, then the man, test and
loc checks; `-R` picks tests by name and leaves the checks out.

## Venus

`vx test` draws on no GPU. These tests do, by `kernel/tools/check-venus.sh`,
each on an image of its own:

| Test | Image's target | Judges |
|---|---|---|
| loinnir-test | `athanor-venus-esp` | Loinnir on Vulkan |
| compose-test | `athanor-compose-esp` | Radharc's GPU renderer against the CPU's |
| menutest | `athanor-menu-esp` | Deskbar's menu as composed |
| gl-test, glmark2-test, vkmark-test | in `kernel/tier1.cmake` | the GL and Vulkan layers; they need tier 1 |

    brimstone-run.sh BRANCH '.claude/skills/remote-test/venus.sh amd64 loinnir-test compose-test menutest'

venus.sh builds the images and runs the tests one after another, on the
AMD iGPU's driver. brimstone's RTX 5070 Ti drives its desktop, whose
display re-probes every two minutes, and a boot that met one stalled
(2026-11-30). Each test's first line says which GPU it ran on. An exit of
2 from a test means it couldn't run, which is no pass.

## What the scripts handle, and why

- **Host name.** The bare name `brimstone` stopped resolving
  (2026-11-23). The script reaches it as `brimstone.local` (mDNS) with
  `-o HostKeyAlias=brimstone`, and pushes the same way. `BRIM_HOST`
  overrides the name.
- **Login shell.** Over a plain `ssh`, brimstone has no `swift` on PATH.
  A stale `.build/debug/vx` then runs and fails in 0 s. Commands run in
  zsh, under `zsh -lic`, with pipefail.
- **Lock.** The checkout is `~/Projects/OS/VectraOS`, and
  `~/vx-brimstone.lock` a directory with an `owner` file: host, pid, start
  time and branch. There is one, so that there is one run at a time: a
  second checkout, for batches of agents, went on 2026-12-25.
  - A lock whose owner is a dead process on this Mac is broken, and its
    run there, which may still be going, is ended first.
  - Any other lock is waited on, for `BRIM_WAIT_MIN` minutes (60 by
    default). After that the script stops with `no-slot` and prints who
    holds it.
  - Don't break a lock by hand unless you know its owner is gone.
- **Memory.** guarded.sh runs the command in a session of its own and
  watches the machine's available memory every 2 s.
- **Disk.** It refuses to start with less than `BRIM_MIN_FREE_GB`
  (20 GB) free.

## Tier 1 links

They take several GB each. Before starting one, tell the other sessions
and cap `LINK_JOBS`.

## Pushing main

After a merge, main goes to brimstone, never to GitHub's origin unless
the owner asks:

    GIT_SSH_COMMAND='ssh -o HostKeyAlias=brimstone' git push brimstone.local:Projects/OS/VectraOS main
