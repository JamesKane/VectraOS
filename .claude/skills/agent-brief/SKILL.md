---
name: agent-brief
description: Brief, watch and land a subagent's work in this tree. Use before spawning any agent that builds, tests, edits or commits here, before splitting work among several agents, and when an agent has gone quiet or has reported. It gives the worktree setup, a short brief that points to the standing rules (rules.md), and what to check before its work is merged.
---

# Briefing an agent

An agent knows only its brief, and you see only its report. The rules that
hold for all of them are in `rules.md`, beside this file. The brief names
that file and says only what is particular to the work. Don't copy the
rules into it: copies went stale (briefs carried a workaround for the macro
plugin long after the build made it).

## Whether to spawn one

- Do it yourself if it takes a handful of commands, or if you would need to
  read all the code again to judge the result.
- **At most four at once**, and fewer when the owner says tokens are short
  (the memory `feedback-one-background-agent`). Each has files of its own.
  `docs/risk.tsv`, `Package.swift`, `IMPORTS.tsv` and the CMake lists are
  everybody's: expect conflicts there, and settle them yourself.
- The Mac runs few boots at a time. Four agents that each boot are slower
  than two, and their tests run out of time.

| Work | Agent |
|---|---|
| A driver or library from chinese-wall's specs | `clean-room-implementer` |
| A question only GPL source answers; the check of its answer | `dirty-room-answerer`, then `dirty-room-reviewer`; tell them to download only under `../chinese-wall`, never into the scratchpad |
| Other code | `general-purpose` |
| Advice on a design question for the owner | `Plan` with model `fable`, read-only; give it the options, not your favourite |
| Finding something across many files | `Explore` |

## The worktree

Make it yourself, from local main. `isolation: "worktree"` starts from
`origin/main`, which has only what the owner last pushed to GitHub.

    cd /Users/jkane/Projects/OS/VectraOS
    git worktree add ../VectraOS-<name> -b <name> main
    ln -s "$PWD/.cache" ../VectraOS-<name>/.cache

The link comes before the first configuring: a tree without it builds
images with no firmware. Start from another branch only if the work needs
it, and boot that branch first (`athanor-uefi-boot`): three agents once
started from a commit that built and didn't boot.

A read-only agent needs no worktree. Give it the path to read.

## The brief

    First read /Users/jkane/Projects/OS/VectraOS/.claude/skills/agent-brief/rules.md
    and follow it.

    Worktree: /Users/jkane/Projects/OS/VectraOS-<name>, branch <name>, at <commit>.

    Goal: <what the system does when this is done, in a sentence or two.
    Why it is wanted.>

    Known: <what you found out already, with file:line, and what you ruled
    out and how. The documents and decisions to read.>

    Yours: <the files or folders it may change.>
    Not yours: <what others are changing now, and who.>

    Decided: <the owner's decisions that bear on it.>

    Done when: <the checks, by name, on which arch; the page; the row.>

    Report by: <a time, two hours at most.>

- **Say what you know, not what you guess.** An agent given a theory comes
  back with it confirmed. Give the symptom and the evidence.
- **Name the job's present owner.** "Which component does this now?" was
  the question missing when 30,000 lines of a second userland were written
  beside the first. If the work is to change a layer, say which, and say
  that nothing is to be written beside it.
- **"Done when" is something the agent can run.** If you can't write it,
  you don't know the work well enough to hand it on.
- **Permissions are explicit.** The rules forbid the board, brimstone and
  merging. Lift one in the brief if the owner has allowed it, and say how
  far.
- Leave out history, praise and warnings that the rules already give.

Write the agent's name, branch and goal in your notes: a session that is
summarised forgets who is working on what.

## While it works

- Its completion notification comes by itself. Start no watcher.
- **Quiet for 30 minutes past what you expected?** Look, don't assume: its
  processes (`ps -axo pid,ppid,etime,command`), and the times of the files
  in its worktree. An agent that "was still working" had waited three hours
  on a hung command, another 86 minutes on two deadlocked tests.
- Ask it with SendMessage, or stop it. Then end what it left running, by
  pid, once you have seen that the processes are its own.
- If main moves under it in a way that matters, tell it.

## When it reports

The report says what the agent believes. Before you pass it on or merge:

1. `git -C <worktree> status --short` is empty, and the commit is the one
   it names. Agents have left pages and test rows uncommitted.
2. Read the diff. Look for a second mechanism, a test that waits or times,
   a limit or a check loosened to pass, and files outside its own.
3. Read the logs of the runs it claims, at that commit. "Passed on the
   second try" is a failure.
4. Answer its questions, or take them to the owner with a recommendation.
5. Land it by the merge-gate skill, one branch at a time. Look at each
   merge before the next step: a suite was once run on a merge that had
   stopped at a conflict.

Say to the owner what you checked and what is only the agent's word.
