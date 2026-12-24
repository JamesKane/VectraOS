# D228. The kernel is Athanor, and Croi goes (2026-12-23, decided by the owner)

Supersedes D2, which lifted Croi whole and slimmed it.

Athanor, a capability micro-kernel designed in its own repository
(`../Athanor-workspace`) and written here in Embedded Swift, takes Croi's
place. The owner set the goal on 2026-12-17: the whole of it on arm64 and
amd64, under the userland there is.

- **The userland is adapted, not rebuilt.** The layers that face the kernel
  (Sys first) change in place, and the programs above them stay
  (`docs/athanor-rework-scope.md` has the map and the plan).
- **Croi is deleted, not kept beside it** (principle 1). Its source is in
  git's history, and the scope's section 13 names the commit and path of
  each part something later may need: rv64 above all, whose devicetree
  code, trees and board notes stay in the tree.
- **What D2 said that still holds:** the kernel is a setup engine
  (principle 4), and the number of its calls has a ceiling that only goes
  down, counted anew in D227.
- **Design is Athanor's.** A finding any user of the kernel would need goes
  into its design; the ABI is `abi.h`'s.
- **Rejected:** Croi and Athanor side by side on the main branch. That is two
  kernels to keep, and every layer that faces them twice.
