# D206. NVIDIA's GPUs get a first-party driver that is a client of the GSP firmware, not NVIDIA's Resource Manager hosted on the device; its implementers read NVIDIA's and Mesa's MIT sources directly, and a host tool generates its constants and structures from NVIDIA's MIT headers (proposed, 2026-12-02; for the drivers team and the owner's review; keeps D4; extends D62, D164)

Status: proposed. Point 3 needs the owner's ruling.

D62 puts NVIDIA (Turing or newer) on the desktop track, first device
the RTX 5070 Ti (`GB203`, pc-9700x), then the RTX 4070 (`AD104`,
pc-7900x). chinese-wall's `specs/nvidia-nova` (01 to 04, at 570.144)
covers GSP boot, the RPC queues, interrupts and the GPU's MMU for both.

A study for another project, `../research/nvidia-bridge-analysis.md`
(2026-12-02), proposes the other way: host NVIDIA's open Resource
Manager (RM, `src/nvidia` and `src/common` of open-gpu-kernel-modules,
MIT) unchanged in a driver process, behind glue that implements its OS
callbacks, and NVKMS beside it for display. This record weighs that
proposal for VectraOS and keeps our stance. Where the study's figures
are used here they are its own, and its grep estimates and
*(unverified)* marks stand.

## Where an NVIDIA driver's work is

Mali is the yardstick: the kernel side, `drivers/gpu/mali`, is about
8,000 Swift lines; the user side is about 35,000 (the compiler's
`valhall` backend 14,600, `graphics/core/mali` 11,200,
`graphics/mali` 9,600). The user side is the larger part.

| Part | Hosting RM would save |
|---|---|
| GSP boot, the RPC queues, interrupts, the GPU's MMU | Little: nvidia-nova 01 to 04 already specify it |
| Channels (GPFIFO), the copy, 3D and compute engines' setup | Real work saved: Nova stops before FIFO, GR, CE and KMS |
| Display | Real work saved: NVKMS is about 110,000 lines |
| The SASS backend of `graphics/compiler` | Nothing |
| `graphics/core/nvidia` (the core's and the Vulkan layer's NVIDIA half) | Nothing |

The study's own estimate of the glue RM needs is 10,000 to 20,000
lines, for about 358 RM callbacks and about 95 NVKMS callbacks (grep
counts, not a link's undefined symbols). That is the size of the
first-party driver it would replace.

The study's upper half (Metal, AIR, Mach-O, NAK on NIR) doesn't
carry over. We compile SPIR-V through our IR to a backend, on the
device at pipeline creation (D174), so NAK's counterpart here is a
second backend beside `valhall`, not NAK itself, which would bring
Rust and Mesa's NIR onto the device.

## The decision

1. **RM and NVKMS don't run on the device.** Hosting them means about
   2.1 million lines of third-party C (1.59 million in `src/nvidia`,
   0.5 million in `src/common`), plus about 26 MB of NVIDIA microcode
   compiled into those sources as C arrays. That breaks:
   - D4 and principles 28 and 29: the device runs first-party Swift or
     C23;
   - principle 1: an OS-callback layer under a foreign driver is a
     portability shim;
   - principle 2: about ten times the whole GPU tree (about 162,000
     lines in `graphics` and `drivers/gpu`);
   - D172: every line would count against the driver's unsafe number,
     which starts at 0 and only falls;
   - the trusted base: an NVIDIA GPU writes its own page tables (an
     own-MMU master, D168), so its driver is in it
     (`docs/hardware/trust.tsv`).

   RM has also never run outside a kernel; Haiku's port runs it in
   Haiku's kernel.
2. **nvidia(3) is a client of GSP-RM.** On Turing and newer the GSP,
   a RISC-V core on the GPU, runs NVIDIA's firmware, which is itself
   RM's "physical" half and does most of the hardware's work. Our
   driver boots it (nvidia-nova 01 to 03), then makes objects with RM's
   own allocation and control calls sent as RPCs. Those objects are the
   device and subdevice, a VA space, channels, and the engines'
   classes. The shape is mali(3)'s (D173): a whole kernel-side driver
   in its own host, serving a native capset of the GPU class. Its
   size is expected near mali(3)'s, not RM's; that is a guess until
   it is built.
3. **The tool and the sources (the owner's ruling).**
   - **A host tool generates constants and structures** from NVIDIA's
     MIT headers into committed Swift. It covers the class method
     headers (`clc997.h` for Ada, `clcd97.h` and `clce97.h` for
     Blackwell, the GPFIFO and copy classes), the control structures
     under `src/common/sdk/nvidia/inc/ctrl/`, and the RPC structures
     GSP-RM takes. This is what `vkgen` already does from `vk.xml` and
     Venus's XML (D121).
   - **The ruling asked:** does Swift generated from a vendor's MIT
     headers count as first-party under D4, as the Vulkan and Venus
     code does? If yes, it is written into D4.
   - **The generated output is pinned.** It names its source tag and
     the header files it read, and it is regenerated only with the
     pin (point 5).
4. **Implementers read the MIT sources directly; only GPL stays
   behind the wall** (the owner, 2026-12-01). Each file's licence is
   checked, as for the Sky1.
   - **Read directly:**
     - open-gpu-kernel-modules at the pin: the order of calls that sets
       up a channel and an engine, and the RPC formats;
     - NVIDIA's open-gpu-doc;
     - Mesa's NVK, NAK and nil, and `src/nouveau/headers`: instruction
       encodings, scheduling control bits, shader headers, QMDs and
       descriptor layouts.
   - **Behind the wall:** nouveau, nova-core and nova-drm (Linux,
     GPL); `kernel-open/nvidia-uvm/uvm_common.c` and everything under
     `kernel-open/nvidia-peermem/` (GPL, as nvidia-nova's README already
     says).
   - **Files without a licence header** need the owner's call before
     anyone reads them. The study counts 497 in open-gpu-kernel-modules,
     all of `src/nvidia/generated` among them. Their only grant is the
     repository's `COPYING`.
5. **The pin is 570.144.** It matches linux-firmware's GSP files and
   nvidia-nova. RM and its firmware are version-locked, so a new pin
   means re-checking the RPCs and regenerating point 3's Swift, and a
   firmware update is a deliberate change.
6. **The firmware is a D164 package.** That covers the GSP image, its
   bootloader, and the booter load and unload images on Ada (FMC on
   Blackwell), at linux-firmware's 570.144 names. It is fetched into
   `.cache/firmware`, never committed, and read only by nvidia(3). Its
   licence (linux-firmware's `LICENCE.nvidia`: unmodified, on an OS
   under an OSI-approved licence; VectraOS is BSD-3-Clause) becomes a
   row of `firmware/README.md`, which is the owner accepting it. This
   is a reading of the licence, not legal advice.
7. **NVIDIA's open driver is a reference on the host.** brimstone runs
   NVIDIA's open kernel module, which D4 allows as a host tool. The
   RPC sequences it sends GSP-RM, logged there, can be committed as
   test data for nvidia(3)'s host tests. This is untried.

## The order

The desktop track's start is still open (D62), and V6c waits for the
owner, so this record orders work without scheduling it.

1. **The generator (point 3)**, once the owner has ruled, with host
   tests that compare its output with the headers' values.
2. **nvidia(3)'s boot on the 5070 Ti**: GSP-RM up, the device and
   subdevice objects, its status in devmgr. nvidia-nova 01 to 03.
3. **A channel with the copy engine:** fill and copy, checked by
   reading back.
4. **Display:** a scan-out surface on the display class (D120), its
   modes through GSP-RM's display objects. The DisplayPort and HDMI
   link work (link training) is the part NVKMS would have given us.
   It needs its own spec section, from RM's MIT display code, before
   it is built.
5. **The user side, beside the kernel side:**
   - a SASS backend in `graphics/compiler` (SM89 and SM120);
   - `graphics/core/nvidia`;
   - loinnir-test's core cases, then the CTS report (D205).

   These split across parallel agents as Valhall's did (D173 §9):
   by spec section and by compiler pass.

Each step lands with its man page (D86), its rows in
`docs/risk.tsv`, and the hardware row moving from planned
(`docs/hardware/support.tsv`, `gpu-nvidia`).

## Not chosen

- **Hosting RM, NVKMS or both in a C driver process** (the study's
  path A): point 1. What it does well: firmware bumps come free, and
  display and engine setup arrive working. The first is narrowed by a
  fixed pin (point 5); the second by reading RM's MIT code directly
  (point 4).
- **NVIDIA's closed user space** (the study's B1): Linux ELF and
  glibc on the device, licences that forbid changes, and the user
  side's work is still ours.
- **NAK as our NVIDIA compiler:** Rust and Mesa's NIR on the device
  (D4), and a second compiler beside `graphics/compiler` (principle 1).
  It is read as a reference instead (point 4).
- **Hand-transcribing NVIDIA's headers:** thousands of method offsets
  and structure layouts. That is the work point 3's generator removes.
