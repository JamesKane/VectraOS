# D182. A device's DMA reach is its BTI's: a window of physical memory and a bus offset, set by devmgr from the first description that exists, enforced by the kernel, which gives every pinned page's device address; no driver holds an offset, and firmware's reserved pools are not a second way to get DMA memory (2026-11-26, decided by the owner, after Fable's review)

The CIX Sky1's audio NoC presents DRAM to the HD Audio controller, the
DMA-350 and the DSP at CPU physical − `0x90000000`, and the HDA reaches
only `0x9000_0000`–`0x1_0FFF_FFFF`; it is behind no IOMMU (the IORT names
nothing in the audio subsystem), and the board has 32 GB, so an ordinary
contiguous allocation can fall outside its reach (sky1-audio 00 §0.3,
02 §2.3). The six boards still to bring up have the same kind of fact in
other forms: the K1's buses reach the first 2 or 4 GiB, the RK3588's and
JH7110's trees give `dma-ranges`, and the Q8B's PCIe sees memory at an
offset. hda(3) carried the Sky1's offset as a parameter of its own.

Two ways were weighed: the firmware's reserved pool (CIX's `RSVL`, 2 MiB
at `0xD0C00000` for the HDA) granted as a physical VMO the driver carves
up, or the BTI. A pool has no pins and no PMTs, so neither D166's DMA
lifetimes nor D169's revocation cover it, and it is a second allocator for
one job. The BTI already carries an address width and a physical window,
narrowed only, and a no-IOMMU BTI's contiguous VMOs are already made inside
its window (`kernel/Kernel/Object/Dma.swift`). What it lacked is the
offset, and a way for devmgr to set the window.

## The decision

- **The BTI says what its device reaches:** its address width, a window of
  physical memory, and a `bus_offset`, so that a pinned page's device
  address is its physical address − `bus_offset` on a BTI without an
  IOMMU. The offset is 0 (device address = physical) unless set. Behind
  an IOMMU the window bounds I/O addresses as before, and an offset is
  refused.
- **The kernel enforces it.** `bti_pin` refuses a page outside the window,
  and gives the device address with the offset applied; the window only
  narrows; the offset, like the memory type, changes only while nothing
  is pinned or quarantined, and must leave the window's first device
  address at 0 or above.
- **devmgr sets it before granting the BTI**, from the first description
  that exists: a devicetree's `dma-ranges` (bus/dt, D154); a host
  driver's description of its bus; ACPI `_DMA`; else a line of the
  driver's record, `dma-window CPU-BASE SIZE BUS-BASE`, the observed
  fact with its source as D168 has a device's coherence. `dma-bits`
  stays the device's own address width, intersected with the window.
- **No driver computes bus addresses.** hda(3)'s `dmaOffset` goes.
- **One window a BTI.** A bus described by several ranges is given the one
  devmgr chooses (the K1's first 2 GiB, as today); a list can come when a
  board needs one.
- **Memory at fixed addresses** (the DSP's firmware regions) is a
  different job: devmgr grants those regions through links, as scmi(3)'s
  shared memory is, pinned through the same BTI. `RSVL` stays unread
  until such a consumer needs it.

## What it replaces

Per-driver offsets (hda's `dmaOffset`), and the firmware pool as a way to
get ordinary DMA memory.

## Consequences

- A small kernel ABI change: `croi_bti_properties_t` gains `bus_offset`
  (24 bytes to 32), applied in the PMT's addresses; DmaSuite checks it.
- devmgr reads `dma-window` from records now; the devicetree's
  `dma-ranges`, a host's bus description and `_DMA` come with V6d, V8 and
  the first firmware that has one.
- On the board (2026-11-26) the HDA took no DMA from memory at
  `0x95xxxxxx`, inside the 2 GiB window (commands fetched, no response
  written, a stream's FIFO error at once), and all of it from its own
  carve-out, 2 MiB at `0xD0C00000`, free RAM in the firmware's map: its
  record's window is the carve-out, the same mechanism narrower.
  AbyssBSD's FreeBSD plays through the whole window, so what fails is the
  window's low end, cause unknown. Open still: the HDA's coherence (its
  `_CCA` is 0; D168's record line if observed otherwise), and a late
  allocation's room in a window this small.

## Under Athanor (2026-12-22, decided by the owner)

A Stream takes the BTI's place, and the decision is the same: the reach and
the offset are the Stream's, set once by devmgr, enforced by the kernel.

- `lease` op 20 REACH(stream, base, length, device base) is the window and
  the offset in one; it narrows only, and only while nothing is attached.
  ATTACH answers the device's addresses and refuses a page outside;
  contiguous memory for the stream comes from inside.
- A platform device gets a Stream if its record has `dma-window`,
  `dma-bits` or `own-mmu`. The first two become its reach; `own-mmu` alone
  reaches all of memory, and devmgr's `status` says so. Any other platform
  device gets its registers and lines and no Stream.
- The Stream has a lease apart from the windows' and lines'. When a host
  dies devmgr severs the windows and lines, and the Stream only once the
  device has stopped: by devmgr's reset or power-off, or, for a device with
  neither, when the next instance answers ready, having quieted it. The
  Stream's pins are the quarantine.
- If devmgr itself dies, all of it is freed with devices live, PCI's too:
  accepted until the kernel has a quarantine.
- The carve-out's frames are found when they are asked for, so a late
  allocation can still fail; reserving them at boot is left for later.
