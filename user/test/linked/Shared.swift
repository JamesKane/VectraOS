// SPDX-License-Identifier: BSD-3-Clause

import CroiRuntime
import Synchronization

// first.c's.
@_extern(c, "first_read_shared") func firstReadShared() -> Int32
@_extern(c, "first_from_second") func firstFromSecond() -> Int32
@_extern(c, "first_shared_address") func firstSharedAddress() -> UnsafeMutablePointer<Int32>
@_extern(c, "first_code_address") func firstCodeAddress() -> UnsafeRawPointer
@_extern(c, "first_text") func firstText() -> UnsafePointer<CChar>

/// Two processes of one program, which share its code and its libraries'
/// (linkmap(6)): each has its own data, neither can make what they share
/// writable, and one goes on when the other has ended. The launcher starts
/// `first` and then `second`, each with the system log, by which each waits
/// for what the other, or the launcher, said:
///
///   first writes the library's variable and says so;
///   second finds the value the file has, writes its own and says so;
///   first finds its own value still, and ends;
///   second, once the launcher has said so, runs the library again.
///
/// That they run one copy is the launcher's to say: it counts the copies it
/// made (its `shared:` line).
@main
struct Shared {
    nonisolated(unsafe) static var log = SystemLog()

    static func main() {
        var count: Int32 = 0
        guard let argv = unsafe td_argv(&count), count == 2 else { return check(false, "one argument, first or second") }
        let first = unsafe strcmp(argv[1]!, "first") == 0
        check(log.open(), "the system log is mapped")
        let shared = unsafe firstSharedAddress()
        if !first { log.wait(for: "linkedshare: first wrote\n") }
        check(unsafe shared.pointee == 11, "the library's variable starts as the file has it, whatever another process wrote")
        unsafe shared.pointee = first ? 100 : 200
        check(firstReadShared() == (first ? 100 : 200), "the library reads what this process wrote")
        sealed()
        if first {
            print("linkedshare: first wrote")
            log.wait(for: "linkedshare: second wrote\n")
        } else {
            print("linkedshare: second wrote")
            log.wait(for: "athanor: launcher: linked-first ended")
        }
        check(firstReadShared() == (first ? 100 : 200), "and still does once the other wrote, or ended")
        check(unsafe firstFromSecond() == 33 && strcmp(firstText(), "read only") == 0, "the shared code and text are whole")
        sealed()
        print(first ? "linkedshare: first passed" : "linkedshare: second passed")
    }

    /// No protection with write in it is given to the library's code, this
    /// program's, or the library's read-only data; nor execute to data.
    static func sealed() {
        let own: @convention(c) (UInt) -> Void = { _ in }
        let write = UInt64(TD_PROT_WRITE), read = UInt64(TD_PROT_READ), execute: UInt64 = 4
        let code = unsafe page(UInt(bitPattern: firstCodeAddress()))
        for at in [code, page(unsafe unsafeBitCast(own, to: UInt.self)), page(UInt(bitPattern: unsafe firstText()))] {
            for prot in [write, read | write, write | execute, read | write | execute] {
                refused(at, prot, "what processes share can't be made writable")
            }
        }
        refused(page(UInt(bitPattern: unsafe firstSharedAddress())), read | execute, "nor a process's data executable")
    }

    static func page(_ address: UInt) -> UInt64 { UInt64(address) & ~4095 }

    static func refused(_ at: UInt64, _ prot: UInt64, _ name: StaticString) {
        check(Int64(td_ath_vm_protect(td_runtime_domain, at, 4096, prot)), is: Int64(ATH_NO_RIGHTS.rawValue), name)
    }
}

/// The system log (the kernel's ring, kernel-athanor/kernel/src/Log.swift: 512
/// slots of 64 bytes from 384, each its sequence, a time, the text's length
/// in bits 16 to 31 of the third word, and up to 40 bytes of text), read
/// from its oldest record as one text.
struct SystemLog {
    var base: UInt = 0
    var next: UInt64 = 0

    mutating func open() -> Bool {
        let memory = td_startup_take(8)  // HandleType.log
        let mapped = td_ath_vm_map(td_runtime_domain, memory, 0, 9 * 4096, 0, UInt64(TD_PROT_READ))
        base = UInt(mapped.r1)
        return memory != 0 && mapped.status == 0
    }

    /// Reads on until the log has said `text`: for as long as that takes,
    /// which is the boot's limit to judge.
    mutating func wait(for text: StaticString) {
        var matched = 0
        while true {
            let slot = base + 384 + UInt(next & 511) * 64
            let sequence = word(slot)
            if sequence != next {
                // Not written yet, being written, or gone: on to the oldest left.
                if sequence != UInt64.max, sequence > next {
                    (next, matched) = (sequence - 511, 0)
                } else {
                    td_sleep(td_monotonic() + 1_000_000)
                }
                continue
            }
            atomicMemoryFence(ordering: .acquiring)
            let length = Int(word(slot + 16) >> 16 & 0xFFFF)
            var bytes = InlineArray<40, UInt8>(repeating: 0)
            for i in 0..<min(length, 40) {
                bytes[i] = UInt8(truncatingIfNeeded: word(slot + 24 + UInt(i & ~7)) >> UInt64(8 * (i & 7)))
            }
            atomicMemoryFence(ordering: .acquiring)
            guard word(slot) == next else { continue }
            next += 1
            for i in 0..<min(length, 40) {
                // A text begins its line, so what doesn't match starts over.
                if unsafe text.utf8Start[matched] != bytes[i] { matched = 0 }
                if unsafe text.utf8Start[matched] == bytes[i] { matched += 1 }
                if matched == text.utf8CodeUnitCount { return }
            }
        }
    }

    /// A word of the mapped ring, which another CPU may be writing.
    func word(_ address: UInt) -> UInt64 {
        unsafe UnsafePointer<Atomic<UInt64>>(bitPattern: address)!.pointee.load(ordering: .acquiring)
    }
}
