# D227. The system call ceiling counts Athanor's calls: 38, and it only goes down (2026-12-23, decided by the owner)

D2 published a ceiling on the kernel's calls that only goes down. It
counted the `CROI_SYS_` names of `user/include/croi/syscall.h`, 94 at the
end. Croi's kernel is deleted from the branch that puts Athanor in its
place, so that count would stand still whatever the kernel did.

- **What is counted now:** the `ATH_CALL_` names that
  `kernel-athanor/kernel/include/athanor/abi.h` numbers, but not
  `ATH_CALL_LIMIT` and not a retired number (`ATH_CALL_RETIRED_n`), which
  answers `ATH_UNSUPPORTED`.
- **The ceiling is the count on this day, 38.** `vx loc --check` holds it.
  As under D2, it only goes down: retiring a call lowers it in the same
  change, and raising it takes a decision entry.
- **The ABI's own limit stays 64** (`ATH_CALL_LIMIT`). It bounds the
  numbers, which are never reused; the ceiling bounds the calls in use.

A family counts as one call: `lease`, `mem`, `debug`, `sched` and
`doorbell` each take an operation as their first argument. So the ceiling
doesn't see an operation added to a family, which a change to `abi.h` and
its page still show.

`croi/syscall.h` stays for now, uncounted: `croi/runtime.h` includes it,
and the C client of the wire format, which only the host's tests compile,
is written against it.

The number D222 is not used here: another branch has decisions D222 to
D226.
