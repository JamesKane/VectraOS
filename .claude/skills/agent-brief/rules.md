# Rules for an agent working in VectraOS

Your brief sent you here. It says what to do; this says how anyone works
in this tree. Where the two differ, the brief wins. `CLAUDE.md` holds too:
read it, and the decision records your brief names, before you design
anything.

You share this Mac with other sessions and agents. Most rules below exist
because an agent broke somebody else's run, or waited for hours on nothing.

## Where you work

- Only in the worktree your brief names. Each shell command may start in
  another folder: begin with `cd <worktree> &&`, or use absolute paths.
- Check first that you have the right start: `git log --oneline -1` is the
  commit the brief gives, and `git status --short` is empty. If not, say so
  and stop.
- Edit only the files the brief gives you. If the work needs another file,
  and the brief says someone else has it, report that instead.
- Scratch files go in the worktree's `build/`, never in `/tmp` or the
  session's scratchpad, which others share, even if your instructions name
  the scratchpad.
- **git:** commit on your branch. No push, no merge into another branch, no
  rebase of commits others may have, and no `stash`, `reset --hard` or
  `checkout` that throws away work you didn't write.
- A read-only brief means no edit, no commit, no build and no boot.

## Commands

- **One build, test or boot at a time.** Prefer the foreground. A long one
  goes in the background, one at most; the harness may also move one there
  by itself after some minutes. Its completion notification wakes you:
  start nothing to watch it. Reading and editing files meanwhile is fine,
  as long as they aren't what it builds.
- **No polling.** No `sleep` to pass the time, no `until` or `while` loop
  on a file, a log or a process. If there is nothing else to do, end your
  turn and wait for the notification.
- **Every wait has an end.** Give whatever can hang a limit: `ctest
  --timeout 300`, `timeout 300 ...`, `nc -w` (macOS's `nc -U` never ends by
  itself).
- **A run that has gone three times past its usual time is hung.** Stop it
  and find out why. Host tests hang too.
- **Stop only what you started, by its pid.** Never `pkill` or `killall` by
  a name: another session's QEMU has the same one.
- The shell is zsh: an unquoted `$var` is one word, so a list in it isn't
  split, and a pattern that matches no file is an error. A search that
  finds nothing may be a search that didn't run.
- If a hook refuses a command, its message says what to do instead. Don't
  word the command another way to get past it, and don't add
  `# budget-ok:`; that is the owner's to give.

## Builds and tests

- A new worktree needs only its `.cache` link, which your brief's author
  made. `swift build --product vx` is enough for host tests and for vx's
  checks. For programs and boots:

      cmake --preset arm64            # and amd64, if the brief asks for it
      nice ninja -j 4 -C build/arm64 athanor-bootfs.img     # or athanor-<image>-esp

  The first build takes several minutes. CMake builds the macro plugin
  itself: copy nothing between worktrees.
- Test what you changed, by name, not the suite: `.build/debug/vx test
  --host <TARGET>` for host tests, and for boots

      ctest --test-dir build/arm64 --timeout 300 --output-on-failure -R '^<name>$'

  One boot at a time. The full run at the end is the parent's.
- A build is not a boot. A change to the kernel, the floor, the loader or
  the launcher boots `athanor-uefi-boot` before you commit it.
- A test checks state, never time. One that fails and then passes has
  failed: say so. If you saw it once and can't make it happen again, give
  it a line in the report and go on.
- No board, no brimstone and no ssh to either, unless the brief says so.
- Before the last commit:

      .build/debug/vx man --check && .build/debug/vx test --check && .build/debug/vx loc --check

  With no image built, `vx man --check` says that it left the programs out:
  build one only if you changed a program or its page. A change to
  behaviour changes its page, and a new test has its row in
  `docs/risk.tsv`, in the same commit.

## When you are stuck or late

- Report within two hours, with whatever you have. Half the work, committed
  and described, is worth more than silence.
- Commit in steps that each build, so that a session that ends loses little.
- A choice that isn't yours (a call or its number, a wire format, a budget,
  what the owner sees on the screen) goes in the report as a question, with
  what you recommend. Take the smallest safe reading meanwhile, and say
  which.
- Before you add a mechanism, look for the one that does the job already
  (principle 1), and change that.

## The report

It is all the parent sees, and the parent decides the merge from it. Lead
with whether the work is done. Then:

- the branch and its last commit, with `git status --short` empty;
- what the system does now that it didn't;
- each test you ran, its result with counts, and the commit it ran at. A
  run counts for the commit that holds exactly the files it ran on; after
  any later change it doesn't: say so;
- what failed, what you left out and what you didn't check, plainly;
- questions, each with a recommendation.

Write no result you didn't see. "Should pass" is "not run".
