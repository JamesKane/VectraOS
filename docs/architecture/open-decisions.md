# Open decisions

Each has a recommended answer. Accepting all of them is a valid reply.
`X-nn` refers to [consistency.md](consistency.md).

## Scope: these set the size of the project

| # | Question | Recommended | What you give up | Ref |
|---|---|---|---|---|
| 1 | Which machines first? | arm64 (QEMU and Orange Pi 6 Plus) and amd64 (QEMU), ACPI only | rv64, Orange Pi RV2, devicetree, for now | X-01 |
| 3 | No C or C++ programs in v1? | yes | ports, glmark2, vkmark, Vulkan CTS | X-03 |
| 4 | Defer Venus, GL ES, the Vulkan layer and CTS? | yes: core library and Mali, CPU rendering in QEMU | GPU testing without the board | X-32 |
| 5 | Defer swarm membership, swarm unlock and replication? | yes; keep remote sessions and import/export | the swarm, in the first release | X-26 |
| 6 | No on-device installer in v1? | yes, install from the host | installing from the machine itself | X-33 |
| 7 | First program list | compositor, input, toolkit, text, terminal, rc, deskbar, tracker, preferences | the other apps and codecs, until later | X-34 |

## Kernel: needed before its interface is fixed

| # | Question | Recommended | Ref |
|---|---|---|---|
| 8 | Add an asynchronous call, so a call in flight can be waited on and cancelled? | yes | X-05 |
| 9 | Add a kernel Counter object as the one timeline? | yes | X-08 |
| 10 | Fixed priority with budgets, or deadline scheduling and intents? | fixed priority with budgets; drop the "intent" principle | X-10 |
| 11 | Ship an IOMMU driver in v1? | interface now, SMMUv3 with the first untrusted DMA device; until then list the trusted drivers | X-15 |
| 12 | Keep the list of register writes that quiets devices at panic? | yes | X-17 |

## Policy

| # | Question | Recommended | Ref |
|---|---|---|---|
| 13 | Put grants and the lock flag in a small store outside the encrypted volume, writable only by the launcher? | yes | X-24 |
| 14 | Which budgets block a merge? | counts and sizes; board timings block releases only | X-35 |
| 15 | May driver changes merge without a board run? | yes, with the run owed and recorded before a release | drivers §7 |
| 16 | May implementers use the clean-room Valhall and panthor specs? The Mali design cannot be built without them or an equal. | yes, the same clean-room rule as before | graphics Q1 |
| 17 | Drop hard links, symlinks, and uid/gid/mode/atime? | yes | storage Q1 |
| 18 | May user-built modules be loaded into the compositor and other trusted processes? | yes, only with the `push` right, with a lamp while loaded | system §11.14 |
| 19 | Except a linking model from Vestra's feature freeze? Shared libraries need one ([vestra-requirements.md](vestra-requirements.md)). | yes | Vestra SPEC §16 |

## Decided

| # | Date | Question | Decision | Ref |
|---|---|---|---|---|
| 2 | 2026-12-27 | Static linking only? | No. Shared libraries and in-process hot reload, from the first version: "shared libraries and hot reload are what makes it hackable." | X-02, system §11 |

The design pages hold smaller questions in their last sections. Their
recommendations stand unless you object.
