# Radxa Dragon Q8B (SC8280XP)

Planned, in V8 (D69). Nothing of ours has run on it. The hardware notes to
work from are AbyssBSD's (`docs/boards/radxa-dragon-q8b/` there; its
`lessons.md` lists what resets the SoC). This page keeps what Croi's design
notes had drawn from them (branch `radxa-dragon-q8b`, `5cf2c7fd99`), none of
it checked on the machine by us. Its rows are in
`docs/hardware/support.tsv`.

## Facts for the kernel and the loader

- **The PCIe SMMUv3 isn't ours.** Firmware leaves it enabled and reserved,
  and the hypervisor polices it: a unit found with `CR0.SMMUEN` set there is
  to be left alone.
- **The apps SMMU is an SMMUv2, and firmware owns it.** Never write a global
  register, never reset it. A stream-match entry is free if it is invalid and
  faulting; a context bank is free if no valid translating entry uses it and
  its CBAR is 0. The only CBAR value to write is `0x1f300`.
- **The order of a claim:** the context bank (TCR's T0SZ from IDR2.UBS, ASID
  the bank's number), then each S2CR, then each SMR, a `dsb st` between. A
  release goes the other way: SMR 0, S2CR to fault, SCTLR 0, TLBIASID and a
  sync.
- **Input addresses are 36 bits**, so walks start at level 1, three levels.
- **Scan-out memory** has to be contiguous and below 4 GiB.
- **The UART is a Qualcomm GENI** (DBG2 type `0x13`), which the loader and the
  kernel don't drive. Its pins are 1.8 V.

## Where Croi's code for it is

QEMU has no SMMUv2, so Croi's driver ran only on a stand-in in RAM laid out as
this SoC's: `kernel/Kernel/Iommu/SmmuV2.swift` at `1c150d19`, with
`docs/kernel/design/iommu.md` ("Arm SMMUv1/v2") at `2ac66a8f`.
