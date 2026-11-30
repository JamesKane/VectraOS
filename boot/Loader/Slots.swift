import BootSlot
import CEFI
import Fmt

/// The system's slots (D204). The ESP holds up to two copies of the kernel,
/// bootfs and command line: slot A at `\croi\`, where the installer put
/// them, and slot B at `\croi\b\`. `\croi\slot` says which one starts, whether
/// that is a trial, and which is the last good one; the loader reads it
/// before the kernel, counts a trial's start, and writes it back before it
/// starts anything (BootSlot has the decisions, and its tests). A volume with
/// no such file starts slot A and says nothing, as it always did. The running
/// system changes the record later through the esp service (update(8)).
enum Slots {
    static let recordPath: StaticString = "\\croi\\slot"

    static func kernelPath(_ slot: BootSlot.Slot) -> StaticString {
        slot == .a ? "\\croi\\kernel.elf" : "\\croi\\b\\kernel.elf"
    }
    static func bootfsPath(_ slot: BootSlot.Slot) -> StaticString {
        slot == .a ? "\\croi\\bootfs.img" : "\\croi\\b\\bootfs.img"
    }
    static func cmdlinePath(_ slot: BootSlot.Slot) -> StaticString {
        slot == .a ? "\\croi\\cmdline" : "\\croi\\b\\cmdline"
    }

    /// The slot to start, after the record is read and, where the decision says so, written. A record that
    /// can't be written for a trial (a trial that can't be counted could start for ever) starts the good slot.
    @unsafe static func choose(boot: BootServices, volume: borrowing BootVolume, console: Console) -> BootSlot.Slot {
        let raw: (buffer: UnsafeMutableRawPointer, size: Int)?
        do throws(LoaderError) {
            unsafe raw = try unsafe volume.readIntoPool(recordPath)
        } catch {
            console.write("slot: ")
            error.report(to: console)
            return .a
        }
        // No file: an ESP without slots.
        guard let raw = unsafe raw else { return .a }
        let record = unsafe BootSlot.Record.decode(RawSpan(_unsafeStart: raw.buffer, byteCount: raw.size))
        unsafe boot.freePool(raw.buffer)
        if record == nil {
            console.write("slot: \\croi\\slot is not a record (bad checksum or version): slot a\n")
        }

        let decision = BootSlot.decide(record) { (slot: BootSlot.Slot) -> Bool in
            volume.exists(kernelPath(slot)) && volume.exists(bootfsPath(slot))
        }
        var slot = decision.slot
        if let write = decision.write {
            let bytes = write.encode()
            var span = bytes.span
            let status = span.withUnsafeBytes { (b: UnsafeRawBufferPointer) -> EFI_STATUS in
                unsafe volume.overwrite(recordPath, b.baseAddress!, count: BootSlot.Record.size)
            }
            if status != EFI_SUCCESS {
                console.write("slot: \\croi\\slot not written: EFI status ")
                console.write(hex: UInt64(status))
                console.write("\n")
                if case .trial = decision.event, let good = record?.good {
                    // Not counted, so not started.
                    slot = good
                    console.write("slot: the trial can't be counted, so the good slot starts: ")
                    console.write(slot.name)
                    console.write("\n")
                    return slot
                }
            }
        }
        describe(decision, record, console)
        return slot
    }

    private static func describe(_ decision: BootSlot.Boot, _ record: BootSlot.Record?, _ console: Console) {
        switch decision.event {
        case .noRecord:
            return
        case .steady:
            console.write("slot: ")
            console.write(decision.slot.name)
            console.write(", ")
            console.write(record?.state.name ?? "")
            console.write("\n")
        case .trial(let left):
            console.write("slot: ")
            console.write(decision.slot.name)
            console.write(", on trial, ")
            console.write(decimal: UInt64(left))
            console.write(" start")
            if left != 1 { console.write("s") }
            console.write(" left after this one\n")
        case .outOfTries:
            console.write("slot: the trial of ")
            console.write(decision.slot.other.name)
            console.write(" is out of starts, falling back to ")
            console.write(decision.slot.name)
            console.write("\n")
        case .missing:
            console.write("slot: the files of the trial ")
            console.write(decision.slot.other.name)
            console.write(" aren't on the volume, falling back to ")
            console.write(decision.slot.name)
            console.write("\n")
        }
    }
}
