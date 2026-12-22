// SPDX-License-Identifier: BSD-3-Clause

import Sys

/// The code of the objects one process has loaded for the programs it
/// starts (D124): one executable Memory an object, filled once from its file
/// and mapped read and execute into every process that runs it.
///
/// It is sealed before any program runs it: the view it was filled through
/// is unmapped, the handle that could write it is closed, and the one kept
/// can only map it read and execute, with no right to copy it. A mapping's
/// rights are its handle's (ath-vm(2)), so nothing can make the pages
/// writable again, in this process or in one it starts.
///
/// An object is known by where its file is in the boot image, and by its
/// build ID. What is held lives as long as this does: its owner is the
/// launcher, and the boot image's files are a fixed set, so there is no
/// bound and nothing is let go. The code is filled from a file's bytes,
/// wherever they are mapped, so a library from a volume can use the same
/// Memory; it needs an identity of its own then, and a bound.
///
/// Its owner calls it from one thread at a time.
public final class SharedCode {
    struct Object {
        let file: UInt64
        let build: [UInt8]
        let memory: UInt64
        let size: UInt64
    }

    /// What was made and what was mapped, in pages.
    public struct Counts {
        /// The objects held, and their code.
        public var objects = 0, codePages: UInt64 = 0
        /// The processes loaded, the times an object's code was mapped into
        /// one, and the pages of all those mappings.
        public var processes = 0, mappings = 0, mappedPages: UInt64 = 0
        /// The read-only pages mapped from the image, each time counted.
        public var filePages: UInt64 = 0
        /// The frames the processes would take besides if each had its own
        /// copy of what is shared.
        public var framesSpared: UInt64 { mappedPages - codePages + filePages }
    }

    /// The boot image, to map read only and no more.
    let image: UInt64
    var objects: [Object] = []
    public internal(set) var counts = Counts()

    /// For programs in the boot image whose Memory is `image` (a handle
    /// with MAP_READ and GRANT, which stays the caller's).
    public init(image: UInt64) throws(Status) {
        let limited = sys(Call.capCopy, image, Rights.mapRead.bits)
        try limited.check()
        self.image = limited.r1
    }

    deinit {
        for o in objects { close(raw: o.memory) }
        close(raw: image)
    }

    /// The sealed code of the object whose file, `bytes`, is at `file` in the
    /// image and has the build ID `build`: made the first time it is asked for.
    func code(_ name: String, _ elf: ElfImage, bytes: RawSpan, file: UInt64, build: [UInt8]) throws(LoadFailure) -> UInt64 {
        for o in objects where o.file == file && o.build == build { return o.memory }
        let size = elf.codeSize
        let memory = try Self.fill(name, elf, bytes: bytes, size: size)
        objects.append(Object(file: file, build: build, memory: memory, size: size))
        counts.objects += 1
        counts.codePages += size / ElfImage.pageSize
        return memory
    }

    /// A Memory of `elf`'s executable segments, sealed.
    static func fill(_ name: String, _ elf: ElfImage, bytes: RawSpan, size: UInt64) throws(LoadFailure) -> UInt64 {
        let made = sys(Call.memCreate, size / ElfImage.pageSize, 3)  // eager, and executable
        guard made.status == 0 else { throw LoadFailure("\(name): no memory for its code", Status(raw: made.status)) }
        // The one handle that can write it: closed here, whatever happens.
        defer { close(raw: made.r1) }
        let view = sys(Call.vmMap, Process.own, made.r1, 0, size, 0, Prot.read | Prot.write)
        guard view.status == 0 else { throw LoadFailure("\(name): can't fill its code", Status(raw: view.status)) }
        for i in 0..<elf.segmentCount {
            guard case .code(let at) = try pages(name, elf, i) else { continue }
            copy(bytes, elf.segments[i], to: view.r1 + at)
        }
        let unmapped = sys(Call.vmUnmap, Process.own, view.r1, size)
        guard unmapped.status == 0 else { throw LoadFailure("\(name): can't seal its code", Status(raw: unmapped.status)) }
        let sealed = sys(Call.capCopy, made.r1, (Rights.mapRead | Rights.mapExec).bits)
        guard sealed.status == 0 else { throw LoadFailure("\(name): can't seal its code", Status(raw: sealed.status)) }
        return sealed.r1
    }

    /// Copies segment `s`'s bytes of the file to `address`.
    static func copy(_ bytes: RawSpan, _ s: ElfImage.Segment, to address: UInt64) {
        guard s.filesz > 0 else { return }
        // Parsing checked that the segment is in the file.
        unsafe bytes.withUnsafeBytes { from in
            unsafe UnsafeMutableRawPointer(bitPattern: UInt(address))!
                .copyMemory(from: from.baseAddress! + Int(s.offset), byteCount: Int(s.filesz))
        }
    }

    /// Where segment `i` of the object `name` comes from.
    static func pages(_ name: String, _ elf: ElfImage, _ i: Int) throws(LoadFailure) -> ElfImage.Pages {
        do throws(ElfImage.Error) { return try elf.pages(of: i) } catch { throw LoadFailure("\(name): \(error.reason)") }
    }

    /// Whether every object's code is sealed: asks the kernel to map it
    /// writable, and for a handle that could, and is refused both.
    public func isSealed() -> Bool {
        for o in objects {
            let mapped = sys(Call.vmMap, Process.own, o.memory, 0, o.size, 0, Prot.read | Prot.write)
            if mapped.status == 0 { _ = sys(Call.vmUnmap, Process.own, mapped.r1, o.size) }
            let copied = sys(Call.capCopy, o.memory, Rights.mapWrite.bits)
            if copied.status == 0 { close(raw: copied.r1) }
            guard mapped.status == UInt64(Status.noRights.rawValue), copied.status == UInt64(Status.noRights.rawValue) else { return false }
        }
        return true
    }
}
