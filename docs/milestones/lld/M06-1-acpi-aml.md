# LLD M06-1: ACPI and AML in devmgr

Milestone: [M6](../M06-board-session.md). Reviewer: Fable, because firmware
bytecode with hardware access is a memory-safety and isolation boundary.
Status: accepted (round 2).

## 1. Scope

The ACPI namespace: loading the DSDT and SSDTs, evaluating the objects that
describe devices, and what devmgr does with the answers. Design:
[drivers §3.1, §4.1](../../design/drivers.md), findings F-drivers-08, -11, -46.

M6 reads the namespace once, at boot. It runs no method for its effect: no
`_ON`, `_OFF`, `_INI`, `_OSC`, `_DSM`, `_TMP`, and no AML write reaches
hardware. Power resources and thermal zones (M10, M12) need writes and a
process that stays; §3.5 says what they add.

On the Orange Pi 6 Plus (tables dumped from the board, read on 2027-01-01):
five `PNP0A08` host bridges, all `_SEG` 0, four of them decoded by four MCFG
allocations (buses 30-4F, 60-7F, 90-AF, C0-FF, one ECAM base); `_CRS` is a
method returning a static template with a bus range, a 32-bit and a 64-bit
window, translation 0; `_STA` is a method reading one byte of a firmware
variable area (`\_SB.GNVA` = `0xFFFE0000`, offsets below `0x2C`). Every
operation region in the three tables is `SystemMemory`.

### 1.1 Changes to the design pages

Made in the change that accepts this LLD.

| # | Change | Why |
|---|---|---|
| S1 | The AML interpreter runs in its own program, `acpi`, not in devmgr (drivers §4.6 "where possible": it is), and in M6 it has no hardware access | F-drivers-08 |
| S2 | A boot without `acpi`'s answer is a supported boot: devmgr keeps M4's rules (drivers §3.4) and says so | An interpreter fault must not cost the session |
| S3 | A host bridge is present if an MCFG allocation names its bus, not because `_STA` says so (drivers §6.1: `_STA` lies) | The board's `_STA` reads firmware memory `acpi` is not given |
| S5 | M6's page: no devmgr platform record part, and this LLD settles no op region access | S1, S4 |
| S4 | M6's platform facts are the kernel's alone (the unit it may take over), one table in the kernel keyed on a table's OEM id and OEM table id, each entry with its source. devmgr's platform record file arrives with its first user (M7) | A file format with no reader settles nothing |

## 2. Types and ownership

| Object | Holds | Owner and life |
|---|---|---|
| table copy | the DSDT and every SSDT, concatenated with a small index, in one Memory | devmgr makes it from its windows and gives `acpi` a read-only handle |
| answer Memory | 256 KiB, the device records (§3.3) | devmgr creates it; `acpi` maps it read-write; devmgr reads it after `acpi` is dead |
| namespace | nodes and values made by loading, and what evaluation stores into them | `acpi`'s persistent arena, never freed |
| frame | a method call's locals, arguments, temporaries and the names it creates | the evaluation arena; gone when the method returns, however it returns |

Lifetime rules, which are what keeps a pointer out of a dead arena:

1. A store into a named object that outlives the call deep-copies the value into
   the persistent arena and is charged to it. The old value is not reclaimed.
2. A return value is copied to the caller's frame.
3. A reference (`RefOf`, `Index`, `CreateXField`'s source) to an object of a
   frame is not stored in anything that outlives that frame, and not returned:
   `AML_UNSUPPORTED`.
4. Names a method creates, by relative or full path, are removed on every exit
   path at every depth.
5. A duplicate name during evaluation is the error `AML_MALFORMED`.

`lib/aml` is the interpreter: pure C, no system calls, no allocator but the two
arenas it is handed. `lib/acpidev` is the record format, written by `acpi` and
read by devmgr. Both are tested on the host.

**Authority.** `acpi` is started with the table Memory, the answer Memory, a
Signal to raise, and `VX_AUTH_LOG`. No lease, no window, no stream, no endpoint
of devmgr's, no namespace mounts: nothing it runs can reach a device. Its budget
is 8 MiB and it runs at driver priority.

**Trust.** Everything `acpi` writes is untrusted. devmgr copies the answer out
of the shared Memory after the domain is dead (so nothing changes under the
parser), and checks every offset, length and range. In M6 nothing in the answer
grants authority: no driver binds to an ACPI device and no window is made from
an address in it. It can only (a) narrow which BARs may be granted and (b) set
the DMA ranges excluded from a segment, under the rule of §4.3.

## 3. Interfaces

### 3.1 lib/aml

```c
struct aml_host {
    // Read width bytes (1, 2, 4, 8) of an operation region. False: not allowed.
    // Null in M6's acpi program: every region read is AML_DENIED.
    bool (*read)(void *ctx, uint8_t space, uint64_t address, unsigned width, uint64_t *out);
    void (*sleep_us)(void *ctx, uint32_t us);
    void (*log)(void *ctx, const char *line); // Debug store, faults
    void *ctx;
};
enum aml_error aml_init(struct aml *, const struct aml_host *, void *arena, size_t,
                        void *scratch, size_t);
enum aml_error aml_load(struct aml *, const uint8_t *table, size_t length); // DSDT first
struct aml_node *aml_root(struct aml *);
struct aml_node *aml_child(struct aml_node *, struct aml_node *after);
struct aml_node *aml_find(struct aml *, struct aml_node *scope, const char *path);
enum aml_error aml_eval(struct aml *, struct aml_node *, const struct aml_value *args,
                        unsigned nargs, struct aml_value *out); // valid until the next eval
```

There is no write callback: a store to an operation region field is the error
`AML_DENIED`. Errors: `AML_OK`, `AML_MISSING` (a name that does not exist),
`AML_DENIED`, `AML_UNSUPPORTED` (an opcode outside the subset), `AML_MALFORMED`,
`AML_LIMIT`.

### 3.2 The subset

| Group | Opcodes |
|---|---|
| namespace | Scope, Device, Processor, ThermalZone, PowerResource, Name, Alias, Method, Mutex, Event, OperationRegion, Field, IndexField, BankField (declared; reading it is `AML_UNSUPPORTED`), CreateBit/Byte/Word/DWord/QWordField, CreateField, External |
| data | Zero, One, Ones, byte/word/dword/qword constants, String, Buffer, Package, VarPackage, Local0-7, Arg0-6, Revision, Debug |
| control | If, Else, While, Break, Continue, Return, Noop, BreakPoint, method call |
| operators | Store, CopyObject, Add, Subtract, Multiply, Divide, Mod, ShiftLeft, ShiftRight, And, Nand, Or, Nor, Xor, Not, FindSetLeftBit, FindSetRightBit, Increment, Decrement, LAnd, LOr, LNot, LEqual, LGreater, LLess, Concatenate, ConcatenateResTemplate, Mid, Index, DerefOf, RefOf, CondRefOf, SizeOf, ObjectType, Match |
| conversion | ToInteger, ToBuffer, ToString, ToHexString, ToDecimalString, FromBCD, ToBCD |
| synchronisation | Acquire (succeeds), Release, Signal, Reset, Wait (succeeds), Sleep, Stall, Notify (ignored), Timer |

`Load`, `LoadTable`, `Unload`, `Fatal` and `DataTableRegion` are
`AML_UNSUPPORTED`. `_OSI` is a built-in that answers false for every string.
`_OS` and `_REV` are built-ins. Integers are 64 bits when the DSDT's revision
is 2 or more, else 32.

### 3.3 The answer

`lib/acpidev`: a header `{magic, count, flags}` and `count` records, each
length-prefixed. Flags: `ACPIDEV_COMPLETE` (every table loaded with no term
skipped at or above a `PNP0A08` device, and each such device's `_SEG`, `_BBN` and
`_CRS` evaluated or absent), `ACPIDEV_TRUNCATED`, `ACPIDEV_HOST_LOST` (what was
dropped or cut was a `PNP0A08` record).

| Record field | From |
|---|---|
| path | the node's full name, at most 63 bytes. A longer one drops the record and sets `ACPIDEV_TRUNCATED` |
| hid, cid[4] | `_HID`, `_CID` (EisaId decoded) |
| uid, adr, seg, bbn | `_UID`, `_ADR`, `_SEG`, `_BBN`; `_SEG` and `_BBN` are 0 when absent |
| status | `_STA`, or 0xF when absent; a bit `status_unknown` if evaluation failed |
| coherent | `_CCA`, inherited from the parents; unknown if none |
| resources[] | `_CRS` descriptors: memory, I/O, bus number, interrupt (number, level/edge, polarity, shared), each address one with base, length, translation, and "produced". Any other descriptor (GPIO, serial bus, vendor) is skipped by its length and counted |
| properties[] | `_DSD` device properties (UUID `daffd814-…`): name and integer, string, reference (a path, marked unresolved if nothing has it) or a list of them. The hierarchical data extension (`dbb8e3e6-…`) is not served; M10 adds a property kind for it |

A record is made for each Device under `\_SB` that has `_HID` or `_ADR`. A
device whose `_STA` clears both "present" and "functioning" is recorded, and
its children are not walked (ACPI §6.3.7). One whose `_STA` could not be
evaluated is walked.

### 3.4 The kernel's platform table

One array in the arm64 kernel: `{OEM id, OEM table id, fact, value, source}`,
matched against the IORT's header. M6 has one fact, `take-over` of the unit at
`0x0B010000` for `CIXTEK`/`SKY1EDK2` (kernel §3.7, [M04-2](M04-2-streams-smmu.md) §4.1).

### 3.5 What later milestones add

A read callback in `acpi` over windows devmgr gives it, listed by devmgr's
platform record; then a write callback, `acpi` staying and serving calls from
devmgr, and `Notify` delivery. A read window is type 3 for ACPI NVS and type 1
for unlisted MMIO, handed over with `VX_R_WINDOW_MAP_READ` only; the kernel
refuses reserved and runtime memory, which is then a kernel question to settle.

## 4. Behaviour

### 4.1 Loading

A definition block is a term list, run once, front to back: declarations make
nodes; `If`/`Else` and stores at module level are executed (EDK2 emits them, and
the Sky1 DSDT opens with `If (Zero) {External…}`); an untaken branch is skipped
by its length, so a name in it costs nothing. A `Method`'s body is kept as
bytes and not parsed. A `Scope` on a missing name makes the intermediate nodes
as unresolved placeholders, so a later table's definitions attach.

**Names inside packages are not looked up.** A NameString element of a
`Package` is stored as an unresolved path: never resolved at load, never invoked
as a method, never read if it names a field. It is resolved when a consumer asks
for it (the answer's reference properties). The board's tables have about a
hundred forward references of this kind, and `_DSD`s naming `I2C0.UXC0`-`UXC3`,
which do not exist.

**Method calls** are recognised only in term position: a name that resolves to a
Method takes as many terms as its argument count. It is not a call as the
operand of `RefOf`, `CondRefOf` or `ObjectType`, as a store target, or in a
package. `CondRefOf` of a missing name is false. Anywhere else a name that
resolves to nothing is `AML_MISSING` and the enclosing statement fails, because
the number of arguments it would have taken is unknown.

Every PkgLength is checked against the end of the term that encloses it, not
only the table. A term that fails (`AML_MISSING`, `AML_UNSUPPORTED`,
`AML_DENIED`) is skipped if it begins with a package length, and the load goes
on; a failed `If` skips its `Else` too. Otherwise, or if it is `AML_MALFORMED`,
loading of that table stops and what was made stays. A duplicate name at load
keeps the first. A skip or stop at or above a `PNP0A08` device clears
`ACPIDEV_COMPLETE`.

### 4.2 Evaluation

`acpi` walks `\_SB` depth first and evaluates each object of §3.3. A failed
evaluation marks that field unknown and goes on. `Sleep` and `Stall` are
honoured up to 100 ms in total, then return at once. When done it writes the
answer and exits.

On the board every `_STA` that reads firmware memory ends unknown; `BAT0._STA`,
which goes through the embedded controller and writes registers, ends
`AML_DENIED`. No host bridge depends on either.

### 4.3 devmgr

| Step | Action |
|---|---|
| 1 | static tables (as now) |
| 2 | copy DSDT and SSDTs; start `acpid`; wait for its death, at most 5 s |
| 3 | end the domain, copy the answer, parse it |
| 4 | enumerate PCI over MCFG, every allocation; match each to the host bridge record with its `_SEG` and with `_BBN` equal to its start bus |
| 5 | exclude DMA ranges, once per segment, for the union of its allocations; then match and start drivers |

**Host windows.** A segment's windows are *known* when the answer is complete
and no host bridge record was dropped or cut (`ACPIDEV_HOST_LOST`), and every MCFG allocation of the segment has exactly one
host bridge record matching it, whose `_CRS` parsed, has a bus-number range equal
to the allocation's and at least one memory window; every memory window has
translation 0, is not empty, does not wrap and ends below 2^48; and every bridge
window devmgr read behind that allocation lies inside one of them (a disabled
window, its base above its limit, and an I/O window are not read). `_STA` plays
no part. I/O descriptors are ignored.

- Known: excluded are every memory window of every `PNP0A08` record of the
  segment (an allocation or not), every BAR and bridge window devmgr itself
  enumerated, and the ECAM ranges. Memory below 4 GiB outside those is usable for
  DMA. A root-bus BAR is granted only if a window of its host bridge contains it.
- Unknown: M4's rule, unchanged (all below 4 GiB and every BAR and window
  above). devmgr says which segment and why.

The exclusion built from the answer never omits what devmgr's own enumeration
requires: a wrong answer can give back only addresses below 4 GiB that no
function's BAR and no bridge window it read covers. Ranges beyond the kernel's
`IOMMU_EXCLUDED` are merged as `lib/devrec/grant.c` `insert` does, joining the
two closest, so a merge does not swallow the low space. If the kernel refuses
the known list, devmgr calls again with M4's.

`status` gains one line `acpi devices=N windows=known|unknown`, and the tree a
file `acpi` listing the records.

## 5. Concurrency

`acpi` has one thread. AML mutexes and events are counters with no blocking:
with one thread there is nobody to wait for. `_GL` likewise; the firmware's
global lock is not taken (M6 runs no method that writes).

devmgr's wait in step 2 is on the Signal and on the domain's death; nothing else
of devmgr is running yet.

## 6. Limits

| Bound | Value | When passed |
|---|---|---|
| tables | 16, 1 MiB each, 2 MiB together | the rest are not loaded; not complete |
| namespace nodes | 8,192 | `AML_LIMIT` |
| namespace depth | 32 | `AML_LIMIT`, so the walk's recursion is bounded |
| persistent arena | 3 MiB | `AML_LIMIT` |
| evaluation arena | 1 MiB | `AML_LIMIT` |
| term nesting (parser recursion) | 48 | `AML_LIMIT` |
| value nesting (packages in packages) | 16, checked where a value is built or stored | `AML_LIMIT`, so copy and serialise are bounded |
| reference chains | a dereference, explicit or by storing through, is exactly one step and never repeats until it reaches a value; a reference made to a reference is made to its target | |
| method call depth | 16 | `AML_LIMIT` |
| terms executed | 1,000,000 an evaluation, 16,000,000 a run | `AML_LIMIT` |
| buffer, string | 64 KiB, which bounds each loop over bytes | `AML_LIMIT` |
| package elements | 4,096 | `AML_LIMIT` |
| records, resources, properties | 512; 32 and 32 a record | `ACPIDEV_TRUNCATED` |
| log lines | 64 a run, 120 bytes, control bytes removed | dropped, counted |
| devmgr's wait | 5 s, a hang limit under the launcher's 10 s of silence | unknown |

The parser recurses, so its depth bound times its largest frame fits the
thread's stack; a host test runs the deepest input on a stack of that size.

## 7. Tests

| Invariant | Broken by |
|---|---|
| no hardware access | a fixture reading and one storing to a field both get `AML_DENIED` |
| bounded | fixtures: `While (One) {}`, self-recursion, term nesting past the bound, a Buffer of 4 GiB, a Package of huge count, a package stored into its own element in a loop, `Local0 = RefOf (Local0)`, a deep `Scope` name |
| lifetimes | store a local buffer to a global, evaluate twice and read it; a method that faults after `Name`, called again; return a `RefOf` of a local |
| a missing name costs only where it is reached | a package naming a missing object loads and gives an unresolved reference; a missing call in an untaken branch is nothing; in a taken one fails the statement alone |
| memory safety | a fuzz target over `aml_load` and every node's evaluation, seeded with the fixtures and, where present, the board's tables |
| the answer is untrusted | a fuzz target over the record parser; truncated and overlapping records |
| `acpi` dies | boot scenario: devmgr says `windows=unknown`, drivers still start |
| `acpi` hangs | boot scenario at the milestone's exit (it waits out the 5 s) |
| windows | host tests of §4.3's rule: incomplete answer, no record for an allocation, two records for one, translation nonzero, an empty or wrapping window, a bridge window outside its host, two allocations in one segment where the second's BARs must be excluded |

Fixtures are our own ASL, compiled once with `iasl`; the bytes are committed
beside the source, so the build needs no `iasl`. The board's tables are not
committed (they are the vendor's). A host test reads them from
`.cache/acpi/orangepi-6-plus/` when present and says that it skipped when not;
it checks the four decoded host bridges, their windows and their `_BBN`, and
that no `_DSD` is lost to a forward reference. QEMU's tables are covered by boot
tests on both architectures (`devmgr.acpi` passes when the host bridge's windows
are known).

## 8. Findings answered

| Finding | By |
|---|---|
| F-drivers-08 | the interpreter's share: §2, its own program with no lease |
| F-drivers-11 | §3.4 (the kernel's fact); devmgr's file with M7 |
| F-drivers-46 | §3.3 properties |

## 9. Review record

| Round | Finding | Blocking? | Answer |
|---|---|---|---|
| 1 | names in packages | yes (1) | §4.1: stored unresolved; the call and `CondRefOf` positions listed; test row rewritten |
| 1 | the `acpi-read` range may be refused | yes (2) | No region windows in M6; presence from MCFG, not `_STA` (S3, §4.3) |
| 1 | lifetimes across arenas | yes (3) | §2 rules 1-5 and fixtures |
| 1 | QEMU and the windows rule | yes (4) | `_SEG`/`_BBN` default 0; translation rule on memory only |
| 1 | unbounded recursions | yes (5) | §6: value nesting, reference chains, namespace depth, enclosing PkgLength |
| 1 | advisories 6-8, 10-16 | no | taken: §3.3, §4.1, §4.3, §6, §7. 9 falls with the windows; 11's claim withdrawn |
| 2 | A-F: reference cycles, bridge windows not read, `HOST_LOST`, M6's page, the table | no | taken; B stands: a QEMU boot test shows a bus range that differs |

## 10. As built [changed: M6]

- The program is `acpid` (`services/acpi`): a module may not share the name of
  `lib/acpi`.
- There is no Signal. devmgr reads the answer only once `acpid` is dead, so its
  death is the signal.
- The wait is 5 s, not 10: the launcher ends a service silent for 10 s, and
  devmgr serves nothing while it waits. Found by the hang scenario.
- `aml_new` returns the interpreter it made in the arena (§3.1's `aml_init`).
