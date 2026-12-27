# Extraction brief

## Goal
This is a new, green-field VectraOS, to be written in Vestra (../../Vestra2,
absolute: /Users/jkane/Projects/OS/Vestra2) once its compiler is complete.
The Swift original (/Users/jkane/Projects/OS/VectraOS, frozen 2026-12-27) is
a guide, not a target. We extract clean design and architecture documents
from it, and fix its contradictions and mistakes so the rewrite moves fast.

- Binary compatibility with the original is a non-goal. Neither is source,
  wire or disk-format compatibility. There are no users. Change anything
  that gets simpler by changing.
- External standards still bind: hardware, UEFI, PCI, USB, TCP/IP, Vulkan,
  FAT32 and the like.

## Sources and limits
- Read code, `man/`, `docs/` (decisions are docs/decisions/D*.md) and git log
  of the original. Code is the truth about what was built; docs say what was
  meant. Where they differ, that is a finding.
- The original and Vestra2 are READ-ONLY. Write only your two files in the new
  project. Build and run nothing.
- Never read Linux or any GPL/LGPL source, and stay out of chinese-wall.

## Deliverable 1: docs/design/<area>.md
A design a competent person could implement from without the Swift:
1. Purpose and scope; what is deliberately out.
2. Concepts and invariants (lifetimes, ownership, lock order, limits).
3. Interfaces: calls, protocols, file trees, formats, with their semantics
   and errors.
4. Behaviour and state machines, including failure, restart and unplug.
5. Budgets and how each is checked.
6. Hardware facts worth keeping (registers quirks, errata, ordering), with
   the source file.
7. Open questions for the owner.
Specify the clean design: where the original was wrong or had two mechanisms
for one job, describe the fixed one and mark it `[changed: F-<area>-NN]`.
Do not copy Swift code or carry over workarounds for Swift. Where Vestra's
ownership, views or capability rows would shape an interface, say so briefly
(see /Users/jkane/Projects/OS/Vestra2/PRIMER.md and SPEC.md); don't invent
language features.
Be dense. Aim for 300-900 lines. Tables over prose. Separate what you read in
code from what you infer; write "unverified" where you did not check.

## Deliverable 2: docs/extraction/findings/<area>.md
One entry per contradiction or mistake, numbered F-<area>-NN:
- kind: contradiction | bug | design mistake | two mechanisms | dead or
  unfinished | doc drift | language workaround
- what, with evidence (path:line in the original, or decision number)
- consequence
- recommended fix for the rewrite (one recommendation, not a menu)
- needs owner decision: yes/no
- confidence: verified (read both sides) or suspected
Start from the faults the original already records (BUGS in man pages,
docs/review.md, docs/freeze.md, docs/unported.md, backlogs, roadmap), then
find what it doesn't record. No padding: a finding must change how the
rewrite is designed or tested.
End with "Not covered": what you did not read.

## Final reply
At most 25 lines: the paths written, the findings that matter most, the
decisions the owner must make, and what you did not cover.
