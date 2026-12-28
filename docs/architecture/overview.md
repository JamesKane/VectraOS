# VectraOS: architecture overview

VectraOS is a capability microkernel operating system for edge hardware:
user-space drivers, its own file system, graphics stack and desktop, and a
swarm of your own machines. It is a hobby system, not hardened. This rewrite
is in C23 and owes the Swift original nothing but its lessons.

**Status.** The decisions in [open-decisions.md](open-decisions.md)'s Decided
table are made and folded into these pages; its open section holds the questions
waiting on the owner. The
pages keep smaller questions in their last sections, and mark values that may
still change as proposed.

**The target** is the first release candidate, **RC1**: the Orange Pi 6 Plus
with every base component except GPU, NPU and VPU drivers
([scope](scope.md)). On the way there comes [the remote loop](remote-loop.md):
changing a running board without booting a host OS. amd64 in QEMU is built and
tested from the start to keep the per-arch seams honest.

## The shape

    apps          terminal, files, editors: one loop each, built on the SDK
    desktop       compositor, input, toolkit, text, settings
    services      fs, net, gate, audio, log, time, launcher
    drivers       devmgr and one process per device instance
    system        calls, sessions, Node protocol, namespaces, rings, launch
    kernel        domains, threads, memory, capabilities, waits, leases
    boot          small UEFI loader, A/B slots each with its boot stage, one BootInfo record

- **The kernel sets up and steps aside.** Bulk data never passes through it.
- **Two planes.** Control is typed calls over one namespace protocol. Bulk
  is one shared-memory ring format with one timeline object.
- **Authority is what you were handed.** Capabilities, per-program
  namespaces, and grants recorded in a store that programs cannot write.
- **Drivers are ordinary processes** holding leases on their hardware, confined
  by an IOMMU (SMMUv3).
- **Changeable while it runs.** Shared libraries, plugins, and service and
  driver restart without a warm boot ([system §11](../design/system.md)).
- **Restart is normal.** One supervision rule, one client reconnect rule.
- **Nothing is versioned before a feature freeze.** Everything is rebuilt
  together; interface hashes and validation still stop mismatched builds.

## Why the original got slow

| Cause | What the rewrite does |
|---|---|
| **Merge gating, the #1 velocity killer** (the owner: "This was the #1 velocity kill in the original.") | Until RC1 stabilisation only a broken build (amd64 or arm64) blocks a merge. Tests are written, quick, and run on demand |
| Userland was built on a kernel that was later replaced | Settle the kernel ABI, with every other area's requirements, before writing userland |
| Two or more mechanisms for one job survived | One definition each, checked in review; a new one names what it removes |
| Contracts were promised and not implemented (deadlines, one wait, budgets) | A promise lands with its check, or is not written; the check reports, it does not gate |
| Security boundaries were added after the interfaces | Rights, grants and net scopes are in the first interfaces |
| Failure paths were afterthoughts (cancel, unplug, restart, panic) | Every interface states them; tests force them |
| Tests were slow or flaky, and boots through a host OS were slow | Quick tests; counts, sizes and timings are reported; [the remote loop](remote-loop.md) replaces host-OS boots |
| Module graph declared several times, two test harnesses, two userland tiers | One build description, one harness, one tier |

## Order of work

The milestones to RC1, their order and their designs are in
[../milestones/](../milestones/README.md).

## Documents

| Page | Covers |
|---|---|
| [open-decisions.md](open-decisions.md) | What the owner decided; new questions go here |
| [remote-loop.md](remote-loop.md) | Changing a running board without a host OS |
| [scope.md](scope.md) | What RC1 holds |
| [../milestones/](../milestones/README.md) | Milestones to RC1 and their high-level designs |
| [names.md](names.md) | Shared names, ports and numbers |
| [consistency.md](consistency.md) | Conflicts found between the design pages and their state; kernel requirements |
| [../design/decisions.md](../design/decisions.md) | Principles; each original decision marked keep, change or drop |
| [../design/kernel.md](../design/kernel.md) | Kernel, calls, ring format |
| [../design/platform.md](../design/platform.md) | Boot, update, build, test, budgets |
| [../design/system.md](../design/system.md) | IPC, namespaces, launch |
| [../design/drivers.md](../design/drivers.md) | Driver model and hardware quirks |
| [../design/storage.md](../design/storage.md) | File system and encryption |
| [../design/services.md](../design/services.md) | Network, swarm, daemons |
| [../design/graphics.md](../design/graphics.md) | GPU core, shaders, APIs, codecs |
| [../design/desktop.md](../design/desktop.md) | Compositor, toolkit, shell, SDK |
| [../extraction/findings/](../extraction/findings/) | Contradictions and mistakes in the original, with evidence |
| [../extraction/verification.md](../extraction/verification.md) | A second reading of the most serious findings |

## Reading the evidence

The extraction pages were written when the rewrite was to be in Vestra; read
their language-specific advice as C23 (decision 46).

The findings come from reading the original, not running it. Many were not
re-checked by the agent that reported them, and parts of each area were not
read; each findings page ends with what it did not cover. Treat an unverified
finding as a test to write, not a fact.
