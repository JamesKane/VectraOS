---
name: merge-gate
description: Merge a finished branch into main the way this project does. Use when asked to merge a branch, or when an agent's work item is done and needs landing. Checks the runs at the branch's final commit, reads their logs, merges --no-ff with the house message, pushes main to brimstone, and cleans up the worktree.
---

# Merging a branch

A branch merges only after it passes at its final commit:

- `vx test --changed` on both arches, on this Mac (the owner, 2026-12-25);
- the ordinary board run, if it changes what the board boots;
- a run on a GPU, if it changes what draws on one.

You check those yourself. Agents have reported board runs made before
their last commit. A documentation-only change needs none of this: it is
committed on main directly.

## 1. Runs at the tip

1. Bring the branch up to main (`git merge main` in its worktree), from a
   clean tree, and find the tip: `git log --oneline -1 BRANCH`. A branch
   that is behind main is tested without what it will meet there.
2. Run what is missing at that commit:
   - **The tests:** in the branch's worktree, in the background:

         swift build --product vx && .build/debug/vx test --changed

     It takes the host tests, both arches' builds and boots, and the
     checks that `docs/risk.tsv` names for the change; `--plan` says which,
     to estimate the time first. After a merge that added tests, configure
     again (`cmake --preset arm64`, `cmake --preset amd64`). Agree with the
     other sessions first who boots QEMU when; don't move it to brimstone.
   - **The board:** the board-run skill's ordinary run, for a change to the
     kernel, the loader, a driver, devmgr, the launcher, a service or the
     desktop.
   - **A GPU:** `vx test` draws on none: its boots compose on the CPU. For
     a change to the GPU's drivers, the shader compiler, Loinnir, the
     Vulkan or GL layer or Radharc's GPU renderer, run its test under Venus
     (remote-test, "Venus") or, for the Mali, the `athanor-gpu*` image for
     it on the board. Venus doesn't stand in for the Mali: `gpu-gaps`
     passed there and turned main red on the board.
3. Read the logs yourself, not the agent's summary:
   - `build/vx/<arch>-test.log` and `host-test.log` in the worktree, and
     vx's last line, `what the change risks passed`;
   - the board: `BOARDRUN DONE passed` and the summary lines above it.

   Note the counts. They go in the message.
4. A check that failed and "passed on rerun" has not passed. A flaky
   check is removed, not retried. Find the cause, or ask. A failure put
   down to the host (its GPU, its memory, its load) leaves that test
   unjudged: say which, and run it before the merge once the host is well.
5. rv64 has no kernel yet and no part in the gate.

## 2. Before merging

- **Agent work committed.** A finished agent may have left documentation
  or test-map changes uncommitted in its worktree. Check
  `git -C <worktree> status --short`, and commit what belongs to the
  work.
- **Bookkeeping.** Run
  `.build/debug/vx man --check && .build/debug/vx test --check && .build/debug/vx loc --check`.
  Each of these is part of the change, in the same commit:
  - pages for new or changed behaviour;
  - `docs/risk.tsv` rows for new tests;
  - `docs/unsafe.tsv` for unsafe counts;
  - `IMPORTS.tsv` rows for lifted files.
- **The main checkout's state.** Another session may be using it. Check
  `git status` and which branch is checked out before switching. If main
  isn't free there, merge from a worktree that has main checked out.
- **Scripts other sessions run.** Their queues run `board-run.sh` from the
  main checkout, and bash reads a script as it goes. Before merging a
  change to one, ask the session that uses it.
- **Main moved.** If main has more than documents that the branch hasn't,
  go back to 1.

## 3. The merge

    git merge --no-ff BRANCH -F MSG

The message:

- a subject, `Merge BRANCH: ` and what the system now does, in plain
  words, with the D-numbers if it has any;
- a body: more of that if the subject can't hold it, then the runs that
  passed and the commit they passed at.

It ends with the Co-Authored-By line. For example:

    Merge save-create: a missing path's reason, and a path's stat, in one request each

    vx test --changed passed at e662937f on both architectures, and the
    ordinary run on the Orange Pi 6 Plus.

Use `-F` with a file, so backticks and quotes survive the shell.

## 4. After the merge

1. Push main to brimstone. Push to GitHub's origin only when the owner
   asks.

       GIT_SSH_COMMAND='ssh -o HostKeyAlias=brimstone' git push brimstone.local:Projects/OS/VectraOS main

2. Update the opening of `docs/roadmap.md`, where things stand, if the
   merge changes it.
3. Update the project memory: what merged, at which commit, and what is
   next.
4. Remove the agent's worktree and branch once they are merged and
   clean. Merged worktrees under `.claude/worktrees/` have held tens of
   GB.

       git -C <worktree> status --short          # must be empty
       git branch --merged main | grep BRANCH     # must list it
       git worktree remove <worktree> && git branch -d BRANCH
