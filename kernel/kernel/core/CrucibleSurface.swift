// [BM] The Crucible's surface, as the core uses it (Athanor design 07 §1, §2; K.46). The core holds no architecture type
// and imports no C: everything the machine must say or do comes through `Crucible`, the one enum each build has (the
// arm64 one in crucible/arm64, the development host's in crucible/host). The protocol is made only of static requirements:
// it costs nothing at run time, and a member a new architecture forgets is a compile error, not a link error.
//
// Only what the core uses today is here. A group of 07 §2 joins when code needs it (Translation and TLB with the memory
// manager, Time and Interrupts with the scheduler); each addition lands with its use, in every Crucible.

protocol CrucibleSurface {
    /// Where the kernel's layout starts (include/handoff.h): the kernel's own RAM, not the machine's lowest.
    static var ramBase: UInt64 { get }
    /// The ELF relocation type a static PIE of this machine has (R_*_RELATIVE), the only one a kernel may have (WarmBoot).
    static var relativeRelocation: UInt64 { get }
    /// One aligned 64-bit word of memory the kernel can read: the loader's handoff, a range table, bootfs.
    static func readWord(_ address: UInt64) -> UInt64
    /// One aligned 64-bit word of memory the kernel can write.
    static func writeWord(_ address: UInt64, _ value: UInt64)
    /// Zero one 4 KiB page of physical memory (K.43: a frame is zeroed before a domain can see it).
    static func zeroPage(_ address: UInt64)
    /// The memory at `address` as a pointer, for the atomics of lib/object (kernel memory is mapped at its own address; the host backs each page with real memory).
    static func pointer(_ address: UInt64) -> UnsafeMutableRawPointer
    /// Translation: make RAM `[base, base + size)`, page aligned, readable (and, when `writable`, writable) by the kernel at its own address,
    /// never executable, and mapped as nothing but RAM. False when the machine cannot map all of it. Mapping what is already mapped is not
    /// an error: the same call twice answers the same, and the second changes nothing.
    static func mapDirect(_ base: UInt64, _ size: UInt64, writable: Bool) -> Bool
    /// This core forgets every translation, and what was written to the tables before is what it reads from then on.
    static func dropTranslations()
}

/// What a mapping allows. Never write and execute together (W^X, 04 §3); the core refuses it before it asks the machine.
struct Access: Equatable {
    var bits: UInt8
    static let read = Access(bits: 1), write = Access(bits: 2), exec = Access(bits: 4)
    /// Device memory (a window's): never cached, never executable. Not a user's choice: only a window's mapping carries it.
    static let device = Access(bits: 8)
    var isDevice: Bool { bits & 8 != 0 }
    /// A window's memory type, in bits 4 and 5 of its mappings' access: 0 Device, 1 WriteCombine (written in any order and together, never cached),
    /// 2 Cached.
    static let writeCombine: UInt64 = 1, cachedWindow: UInt64 = 2
    static func window(type: UInt64) -> Access { Access(bits: 8 | UInt8(truncatingIfNeeded: type) << 4) }
    var windowType: UInt64 { UInt64(bits >> 4 & 3) }
    /// Uncached RAM (`MemoryObject.flagUncached`): the same bits with no `device`, for a frame is behind it.
    static let uncached = Access(bits: 16)
    var isUncachedMemory: Bool { bits & 0x18 == 16 }
    /// Whether the kernel may read and write the page through its direct map, which is cached.
    var isKernels: Bool { bits & 0x38 == 0 }
    static let none = Access(bits: 0)
    var canRead: Bool { bits & 1 != 0 }
    var canWrite: Bool { bits & 2 != 0 }
    var canExec: Bool { bits & 4 != 0 }
    var isWX: Bool { bits & 6 == 6 }
}

/// Translation (07 §2), the user half. A root names one address space. The machine builds its page tables out of frames the core
/// gives it (`tableFrame`: a zeroed frame's physical address, or `nil`), and gives them back through `release` when the root goes.
/// Every virtual address is a page's (4 KiB aligned) and below `userLimit`.
protocol CrucibleTranslation {
    /// The lowest and the highest-plus-one virtual address the machine lets user mappings take (the first granule stays unmapped).
    static var userBase: UInt64 { get }
    static var userLimit: UInt64 { get }
    /// A new, empty address space. `nil`: no table frame, or as many address spaces as the machine can tell apart exist.
    static func newRoot(tableFrame: () -> UInt64?) -> UInt64?
    /// Maps one page. `false` when a table frame is needed and none is left, or the page is already mapped.
    static func map(_ root: UInt64, _ va: UInt64, _ pa: UInt64, _ access: Access, tableFrame: () -> UInt64?) -> Bool
    /// Unmaps one page. The page's physical address, or `nil` when it was not mapped. Another core may use the old translation until `settle`.
    static func unmap(_ root: UInt64, _ va: UInt64) -> UInt64?
    /// Changes one mapped page's access. `false` when it is not mapped. Another core may use the old one until `settle`.
    static func protect(_ root: UInt64, _ va: UInt64, _ access: Access) -> Bool
    /// Once it returns no core uses a translation that an `unmap` or a `protect` before it, by this core, took back. One call does for many pages.
    static func settle()
    /// The page at `va` and what it allows, `Access.device` with it for one the kernel keeps off: a window's, or uncached RAM.
    static func translate(_ root: UInt64, _ va: UInt64) -> (pa: UInt64, access: Access)?
    /// 0 when a page is mapped at `va`; else the size of the aligned piece of address space around it that has none (a page, or all that a
    /// table which is not there would cover). What walks a range asks it, so that the walk is of the tables that exist, not of the range.
    static func hole(_ root: UInt64, _ va: UInt64) -> UInt64
    /// Frees the root and every table frame it holds, through `release`. Mappings must be gone, or are dropped without ceremony.
    /// No core is on it. Every core has dropped its translations before a frame is released or another root can be told from it by the same tag.
    static func destroyRoot(_ root: UInt64, release: (UInt64) -> Void)
}

/// The cores (07 §2). `currentCore` is the index of the core running this code (0 is the boot core); `kick` interrupts another core so it
/// looks at its queue. The host's cores are virtual: the tests say which one is running.
protocol CrucibleCpu {
    static var coreCount: Int { get }
    static var currentCore: Int { get }
    /// Whether the core running this code is of a design made small to save power, beside faster ones on some machines (core/Scheduler.swift).
    static var isSlowCore: Bool { get }
    static func kick(_ core: Int)
    /// Time (07 §2): monotonic nanoseconds, and this core's one-shot timer, set to an absolute time (a time past fires at once) or stopped.
    static func nanoseconds() -> UInt64
    /// The counter those are made of, as a program reads it (`counterHz` a second).
    static func counter() -> UInt64
    static func armTimer(atNanoseconds: UInt64)
    static func stopTimer()
    /// Interrupts (05 §3, Line). Each one reaches `Lines.fire` as a KEY below `Lines.keys`: arm64 a GIC SPI's id, or 1024 + an ITS event;
    /// amd64 core * 256 + the IDT vector. A wired interrupt's key is its number where `wiredKeyIsNumber` (arm64), else a key of `vectorKeys`.
    static var wiredKeyIsNumber: Bool { get }
    /// The keys a line may take on `core`: [from, to).
    static func vectorKeys(core: Int) -> (from: UInt64, to: UInt64)
    /// A wired interrupt: `number` is the controller's (arm64 a GIC interrupt id, amd64 an I/O APIC input). Configured to reach `core` as `key`,
    /// left masked. False if the controller has no such interrupt.
    static func lineConfigure(_ number: UInt64, key: UInt64, core: Int, level: Bool, activeLow: Bool) -> Bool
    /// Masks or unmasks it at the controller.
    static func lineMask(_ number: UInt64, key: UInt64, masked: Bool)
    /// Whether message interrupts (MSI, MSI-X) can be made (arm64: a GICv3 ITS; amd64: always, the local APIC's address).
    static var messageReady: Bool { get }
    /// Makes `key` the vector of a message from PCI function `requester`, delivered to `core`: what the device writes, and where.
    static func messageProgram(requester: UInt64, key: UInt64, core: Int) -> (status: Status, address: UInt64, data: UInt64)
    /// Undoes it: the device's message reaches nothing.
    static func messageRelease(requester: UInt64, key: UInt64)
    /// Moves an interrupt to `core` (STEER), the Lines lock held. Reached as `key` until now and as `to` from now (the same key where keys are
    /// the same on every core); `from` is its core until now. Wired (`number` the controller's): its mask stays as it was; `busy` if it cannot
    /// move now (amd64: a level interrupt the I/O APIC holds in service). A message vector (`number` the requester id): what the device writes
    /// from now on (arm64: unchanged, the ITS moves the event; amd64: the new core's address and vector). `invalid` for a core it cannot reach.
    static func lineMove(_ number: UInt64, message: Bool, key: UInt64, to newKey: UInt64, from: Int, core: Int) -> (status: Status, address: UInt64, data: UInt64)
    static func relax()
    /// Two steps make the instructions written to physical pages visible to instruction fetch, on every core, before each time a page becomes
    /// executable somewhere (`Domain`'s touch, and vm_protect). `cleanCode` brings what was written to one page to where instruction fetch reads
    /// from; `syncCode`, once after any number of those, has every core forget the instructions it holds: those of the page `only`, the one that
    /// was cleaned, or all (0). It is done on every core when `syncCode` returns, and only then may a page be made executable.
    static func cleanCode(_ physical: UInt64)
    /// Everything written to one page is in memory, and no cache on the way to a device holds a line of it (nothing to do where devices see the
    /// caches).
    static func dropCached(_ physical: UInt64)
    static func syncCode(only: UInt64)
    /// The user-readable clock (support page): ticks a second and which counter it is (abi.h ATH_COUNTER_*).
    static var counterHz: UInt64 { get }
    static var counterKind: UInt64 { get }
    /// The user thread pointer (TLS base) of the thread now running: tpidr_el0, FS base.
    static func setThreadPointer(_ value: UInt64)
}

/// A thread's registers (07 §2, Context). The core never reads one: it asks for a frame that will start at `entry` with stack `sp`
/// and argument `arg`, and for the argument and result registers of a call. A frame is `frameWords` words at an address the core gives.
protocol CrucibleContext {
    static var frameWords: Int { get }
    /// The user FP/SIMD state (`fpWords` words, 64-aligned): saved as a thread leaves a core, restored as one is picked, zeroed at creation.
    static var fpWords: Int { get }
    static func saveFP(_ area: UInt64)
    static func restoreFP(_ area: UInt64)
    static func initFP(_ area: UInt64)
    /// Makes a frame a debugger or a fault handler wrote safe to resume: user mode, no privilege it did not have, and a pc the return can take.
    static func confineToUser(_ frame: UInt64)
    static func initFrame(_ frame: UInt64, entry: UInt64, sp: UInt64, arg: UInt64)
    static func setResult(_ frame: UInt64, _ index: Int, _ value: UInt64)
    /// A result register of a saved frame (what `setResult` wrote there).
    static func result(_ frame: UInt64, _ index: Int) -> UInt64
    /// The call a thread made: its number and its arguments 0 to 5, as the ABI header's registers hold them.
    static func callNumber(_ frame: UInt64) -> UInt64
    static func argument(_ frame: UInt64, _ index: Int) -> UInt64
    /// The program counter, stack pointer and first argument register of a saved frame (a fault call reports them; ResumeAt changes them).
    static func programCounter(_ frame: UInt64) -> UInt64
    static func setProgramCounter(_ frame: UInt64, _ value: UInt64)
    static func stackPointer(_ frame: UInt64) -> UInt64
    static func setStackPointer(_ frame: UInt64, _ value: UInt64)
    static func setFirstArgument(_ frame: UInt64, _ value: UInt64)
    /// The second argument register (x1, rsi): the first thread of the first program gets its bootfs handle there.
    static func setSecondArgument(_ frame: UInt64, _ value: UInt64)
    /// A firmware function of the closed Trap set (Hardware.swift): 0 probe (arm64 the PSCI version, amd64 the RSDP), 1 system reset, 2 system off.
    /// `.unsupported` when the machine has no way; a reset or an off that works does not return.
    static func firmware(_ fn: UInt64, _ a1: UInt64, _ a2: UInt64) -> (status: Status, value: UInt64)
    static func setThirdArgument(_ frame: UInt64, _ value: UInt64)
    /// The fourth (x3, rcx): the first thread of the first program gets the kernel's command line there, a Memory's handle.
    static func setFourthArgument(_ frame: UInt64, _ value: UInt64)
    /// Makes `root` this core's user address space. Host: a note for the tests.
    static func activate(_ root: UInt64)
    /// This core stops using any domain's address space (it runs on the kernel's own), so that space can be freed.
    static func activateBoot()
    /// `count` bytes at a kernel address, to the console (whole: lines from different cores do not mix inside one call).
    static func consoleWrite(_ kernelAddress: UInt64, _ count: UInt64)
    /// A thread blocked in a call will issue it again when it next runs (its saved pc moves back over the call instruction).
    static func restartCall(_ frame: UInt64)
    /// Cleans `length` bytes at a kernel address to the point of coherency: what the CPU wrote there is in RAM, so it outlives a reset that drops the
    /// caches (the panic record).
    static func cleanToMemory(_ address: UInt64, _ length: UInt64)
}
