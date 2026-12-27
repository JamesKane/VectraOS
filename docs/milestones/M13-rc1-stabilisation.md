# M13: RC1 stabilisation (high-level design)

## Goal

Declare RC1 on the Orange Pi 6 Plus: feature freeze, versioning and the chosen
gates switched on, open faults fixed, and evidence for every row of
[scope](../architecture/scope.md) "In RC1".

## Scope

| In | Out |
|---|---|
| feature freeze and the freeze list ([decisions](../design/decisions.md) §4) | new features, anything in scope "Not in RC1" |
| choosing and switching on gates (decision 14; [platform](../design/platform.md) §4.6, §5) | amd64 release criteria (decision 31) |
| budgets judged on the board; board runs owed (decision 15) | |
| findings sweep, fixes, release image, first-install and recovery steps (remote-loop §7) | on-device installer (decision 6) |

## Needs

M0 to M12, each with its exit shown or its gaps listed.

## Parts and order

1. **Inventory** (before the freeze): a table of scope rows against the evidence that shows each; every finding id in `extraction/findings` marked closed, deferred with reason, or open; every value still "(proposed)" or "unset" settled from measurement (storage Q4, platform §5 "report" rows that matter).
2. **Baseline**: record all budget rows on the board on release builds; run `board-test`; full QEMU suite on both arches.
3. **Gate choice** (owner, Q1): made on the baseline figures, so no gate starts out failing.
4. **Freeze**: features stop; one change switches on the freeze list: protocol version numbers and negotiation, interface baselines and compatibility checks, append-only ordinals, call-count and interface ceilings, on-disk format version and feature checks. Stamps, fingerprints and validation were on from the start and stay.
5. **Fix** under the chosen gates.
6. **Release**: build from a clean tree, update the board over the loop, final acceptance run, record the commit and results.

## Interfaces the release fixes

| Boundary | Versioned how (M13-1 settles) |
|---|---|
| kernel ABI, BootInfo, slot record, manifest, panic record | build stamp today; numbers and baselines at freeze |
| `gate` and 9P extension strings, typed service protocols, compositor protocol, ring formats | negotiation and ordinals |
| Taisce volume, trusted store, settings, theme and record files | format version and feature flags |
| shared libraries | unchanged: interface hashes, no stable ABI (system §11) |
| `vx` against a node | the client built with each base is kept (remote-loop R12) |

## Findings to close

F-decisions-10, -11, -12, -13, -17, -18, -22; F-platform-22, -23, -24, -28;
F-system-27; F-drivers-51, -53; F-storage-31; F-desktop-37.
The sweep in step 1 also catches any finding no earlier milestone claimed.

## Low-level designs

| Id | Title | Must settle | Reviewer |
|---|---|---|---|
| M13-1 | What versioning means | per boundary: what is numbered, what is negotiated, what is refused, how a baseline is checked, what RC1 promises to the next build (Q2), how a push crosses a version change with fallback | Fable: an interface everything builds on |

The inventory, gate list and release steps are lists, not designs.

## Hardware sessions

| Session | The person |
|---|---|
| H13-1 baseline | prepares monitor, keyboard, mouse, speakers, stick, card; runs the budget batch and `board-test`, answering look and listen checks |
| H13-2 fix batches | as needed, warm boots first, then updates, then watchdog, panic and power-cut tests (remote-loop §3.1) |
| H13-3 recovery | breaks a slot on purpose and watches the fallback; performs a first install from nothing using only the written steps (host boot, recorded) |
| H13-4 acceptance | on the release build: the H11-1 use script, `board-test`, a day of ordinary use with serial captured |

## Exit: show

- A table with every RC1 scope row and its evidence, from the release commit.
- Every finding closed or listed as deferred with a reason.
- The chosen gates running and passing; budgets on the board recorded, with any accepted miss named.
- An update from the previous build to RC1 over the loop, and a fallback from a broken one.
- First install and recovery done from the written steps.
- `remote.host_os_boots` since M6, with reasons.
- amd64 builds; its QEMU suite reported.

## Risks and unknowns

- Switching on version and ceiling checks late may show designs that never counted on them: M13-1 may start any time and should before M12 ends.
- Board time is the bottleneck: one board, a person for every run (F-decisions-22).
- The PSCI reset hang (drivers §6.1, about 1 in 35) is unfixed and may fail long runs.
- Budgets never measured on this kernel may miss by far.

## Questions

| # | Question | Recommendation |
|---|---|---|
| Q1 | Which gates switch on (decision 14 leaves it to stabilisation)? Ask at step 3. | Both arches build; host unit and QEMU boot tests; the remote-loop fault list; versioning checks. Budgets, size and lint keep reporting only. A board run stays owed per release, never per merge |
| Q2 | Must later builds read an RC1 volume and trusted store? | Yes: from the freeze, on-disk formats change only behind a version or feature flag |
