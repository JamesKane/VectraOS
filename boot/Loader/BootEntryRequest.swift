import BootEntry
import CEFI
import Fmt

/// The boot entry (D187). When `\croi\bootentry` is on the volume the
/// loader came from, it makes a `Boot####` load option for its own file,
/// puts it in `BootOrder` and removes the request, all before
/// ExitBootServices, since the kernel calls no firmware after it. The
/// library BootEntry builds and edits the bytes; this is the firmware around
/// them. It allocates one pool block and frees it.
enum BootEntryRequest {
    static let path: StaticString = "\\croi\\bootentry"

    // Where each buffer is in the pool block.
    private static let blockSize = 8192
    private static let orderOffset = 0  // BootOrder as read: 512 bytes
    private static let orderCapacity = 512
    private static let ownPathOffset = 512  // the loader's device path: 1024
    private static let optionOffset = 1536  // the option made: 1024
    private static let probeOffset = 2560  // one Boot#### read: 1024
    private static let bufferCapacity = 1024

    /// Acts on the request, if there is one, and reports on the console.
    /// A failure is reported and the boot goes on.
    @unsafe static func run(
        image: EFI_HANDLE?, systemTable: UnsafeMutablePointer<EFI_SYSTEM_TABLE>, boot: BootServices,
        volume: borrowing BootVolume, console: Console
    ) {
        let request: (buffer: UnsafeMutableRawPointer, size: Int)?
        do throws(LoaderError) {
            unsafe request = try unsafe volume.readIntoPool(path)
        } catch {
            console.write("boot entry: ")
            error.report(to: console)
            return
        }
        guard let request = unsafe request else { return }
        let ask = unsafe request.size <= 256
            ? BootEntry.parseRequest(unsafe RawSpan(_unsafeStart: request.buffer, byteCount: request.size)) : nil
        unsafe boot.freePool(request.buffer)
        guard let ask else {
            console.write("boot entry: malformed request \\croi\\bootentry, removed\n")
            removeRequest(volume, console)
            return
        }

        var keep = false
        do throws(LoaderError) {
            let block = try unsafe boot.allocatePool(blockSize)
            defer { unsafe boot.freePool(block) }
            let variables = unsafe Variables(systemTable.pointee.RuntimeServices)
            switch ask {
            case .list:
                try unsafe list(variables, block, console)
            case .place(let placement):
                try unsafe place(placement, image: image, boot: boot, variables, block, console)
            }
        } catch {
            keep = true  // a later boot may do it
            console.write("boot entry: ")
            report(error, console)
            console.write("boot entry: request kept\n")
        }
        if !keep { removeRequest(volume, console) }
    }

    private static func removeRequest(_ volume: borrowing BootVolume, _ console: Console) {
        let status = volume.remove(path)
        if status == EFI_SUCCESS {
            console.write("boot entry: request removed\n")
        } else {
            console.write("boot entry: request not removed: EFI status ")
            console.write(hex: UInt64(status))
            console.write("\n")
        }
    }

    private static func report(_ error: LoaderError, _ console: Console) {
        switch error {
        case .firmware(let what, let status):
            console.write(what)
            console.write(" failed: EFI status ")
            console.write(hex: UInt64(status))
            console.write("\n")
        case .unsupported(let what, let detail):
            console.write(what)
            console.write(" (")
            console.write(hex: detail)
            console.write(")\n")
        case .kernel(let what), .baseline(let what):
            console.write(what)
            console.write("\n")
        }
    }

    // MARK: Making the entry

    @unsafe private static func place(
        _ placement: BootEntry.Placement, image: EFI_HANDLE?, boot: BootServices,
        _ variables: Variables, _ block: UnsafeMutableRawPointer, _ console: Console
    ) throws(LoaderError) {
        // The loader's own file: its device's path and its file path.
        guard let image = unsafe image else { throw .unsupported("no loader image handle", 0) }
        let loaded = try unsafe boot.handleProtocol(.loadedImage, on: image, as: EFI_LOADED_IMAGE_PROTOCOL.self)
        guard let filePath = unsafe loaded.pointee.FilePath else { throw .unsupported("loader image has no file path", 0) }
        // A device path's pointer has no length, so a window over it: the
        // library reads to the end node and no farther.
        let file = unsafe RawSpan(_unsafeStart: filePath, byteCount: 2048)
        var device: UnsafeMutablePointer<UInt8>? = nil
        if let handle = unsafe loaded.pointee.DeviceHandle {
            unsafe device = try? unsafe boot.handleProtocol(.devicePath, on: handle, as: UInt8.self)
        }
        let deviceStart = unsafe device.map { UnsafeRawPointer($0) } ?? UnsafeRawPointer(block)
        let deviceSpan = unsafe RawSpan(_unsafeStart: deviceStart, byteCount: device == nil ? 0 : 2048)
        var ownPath = unsafe MutableRawSpan(_unsafeStart: block + ownPathOffset, byteCount: bufferCapacity)
        guard let pathSize = BootEntry.ownPath(device: deviceSpan, file: file, into: &ownPath) else {
            throw .unsupported("loader's device path", 0)
        }
        let path = unsafe RawSpan(_unsafeStart: block + ownPathOffset, byteCount: pathSize)
        var option = unsafe MutableRawSpan(_unsafeStart: block + optionOffset, byteCount: bufferCapacity)
        guard let optionSize = BootEntry.loadOption(description: "VectraOS", filePath: path, into: &option) else {
            throw .unsupported("loader's load option", UInt64(pathSize))
        }
        let made = unsafe RawSpan(_unsafeStart: block + optionOffset, byteCount: optionSize)

        var order = try unsafe readOrder(variables, block)

        // Reuse an entry for this path: among BootOrder's, then in the
        // run of numbers from 0 to the first free one.
        let probe = unsafe block + probeOffset
        var number: UInt16? = nil
        var free: UInt16? = nil
        var probed = 0
        for i in 0..<order.count where number == nil {
            let candidate = order.numbers[i]
            if unsafe readOption(variables, candidate, probe, &probed) == EFI_SUCCESS,
               BootEntry.loadOption(unsafe RawSpan(_unsafeStart: probe, byteCount: probed), hasFilePath: path) {
                number = candidate
            }
        }
        if number == nil {
            var candidate: UInt16 = 0
            while true {
                let status = unsafe readOption(variables, candidate, probe, &probed)
                if status == EFI_NOT_FOUND {
                    free = candidate
                    break
                }
                if status == EFI_SUCCESS,
                   BootEntry.loadOption(unsafe RawSpan(_unsafeStart: probe, byteCount: probed), hasFilePath: path) {
                    number = candidate
                    break
                }
                guard candidate < UInt16.max else { break }
                candidate += 1
            }
        }
        guard let chosen = number ?? free else { throw .unsupported("no free Boot#### number", 0xFFFF) }
        let reused = number != nil

        // The option: written if it is new or differs from what is there.
        // On a reuse `probe` still holds it, from the read that matched.
        if !reused || !BootEntry.same(unsafe RawSpan(_unsafeStart: probe, byteCount: probed), made) {
            let status = unsafe withBootName(chosen) { name in
                unsafe variables.set(name, from: block + optionOffset, size: optionSize)
            }
            guard status == EFI_SUCCESS else { throw .firmware("SetVariable Boot####", status) }
        }

        guard let changed = order.place(chosen, placement) else { throw .unsupported("BootOrder is full", 0) }
        if changed {
            try unsafe writeOrder(variables, order, block)
        }

        console.write("boot entry: ")
        writeBootName(console, chosen)
        console.write(reused ? " reused, " : " added, ")
        console.write(placement == .first ? "first\n" : "last\n")
        writeOrder(console, order)
    }

    // MARK: Listing

    @unsafe private static func list(
        _ variables: Variables, _ block: UnsafeMutableRawPointer, _ console: Console
    ) throws(LoaderError) {
        let order = try unsafe readOrder(variables, block)
        writeOrder(console, order)
        let probe = unsafe block + probeOffset
        var probed = 0
        for i in 0..<order.count {
            let number = order.numbers[i]
            console.write("boot entry: ")
            writeBootName(console, number)
            let status = unsafe readOption(variables, number, probe, &probed)
            guard status == EFI_SUCCESS else {
                console.write(status == EFI_NOT_FOUND ? " missing\n" : " unreadable\n")
                continue
            }
            let option = unsafe RawSpan(_unsafeStart: probe, byteCount: probed)
            guard let range = BootEntry.filePathList(ofLoadOption: option),
                  let description = BootEntry.description(ofLoadOption: option),
                  let attributes = BootEntry.attributes(ofLoadOption: option)
            else {
                console.write(" malformed\n")
                continue
            }
            console.write(attributes & BootEntry.loadOptionActive != 0 ? " active " : " inactive ")
            console.write("\"")
            writeUCS2(console, option, description)
            console.write("\" ")
            let list = option.extracting(range)
            if let name = BootEntry.lastFileName(inPath: list) {
                writeUCS2(console, list, name)
            }
            console.write("\n")
        }
    }

    // MARK: Variables

    /// BootOrder as it is: empty if there is none; an error if it can't be
    /// read or won't fit (the loader would lose entries writing it back).
    @unsafe private static func readOrder(
        _ variables: Variables, _ block: UnsafeMutableRawPointer
    ) throws(LoaderError) -> BootOrder {
        var size = 0
        let status = unsafe withUCS2("BootOrder") { name in
            unsafe variables.get(name, into: block + orderOffset, capacity: orderCapacity, size: &size)
        }
        if status == EFI_NOT_FOUND { return BootOrder() }
        guard status == EFI_SUCCESS else { throw .firmware("GetVariable BootOrder", status) }
        guard let order = BootOrder(bytes: unsafe RawSpan(_unsafeStart: block + orderOffset, byteCount: size)) else {
            throw .unsupported("BootOrder (odd, or over 128)", UInt64(size))
        }
        return order
    }

    @unsafe private static func writeOrder(
        _ variables: Variables, _ order: BootOrder, _ block: UnsafeMutableRawPointer
    ) throws(LoaderError) {
        var span = unsafe MutableRawSpan(_unsafeStart: block + orderOffset, byteCount: orderCapacity)
        guard let size = order.write(into: &span) else { throw .unsupported("BootOrder too large", 0) }
        let status = unsafe withUCS2("BootOrder") { name in
            unsafe variables.set(name, from: block + orderOffset, size: size)
        }
        guard status == EFI_SUCCESS else { throw .firmware("SetVariable BootOrder", status) }
    }

    /// Reads Boot`number` into `buffer`. EFI_SUCCESS (`size` bytes), or
    /// EFI_NOT_FOUND, or a failure, EFI_BUFFER_TOO_SMALL for one too long.
    @unsafe private static func readOption(
        _ variables: Variables, _ number: UInt16, _ buffer: UnsafeMutableRawPointer, _ size: inout Int
    ) -> EFI_STATUS {
        var count = 0
        let status = unsafe withBootName(number) { name in
            unsafe variables.get(name, into: buffer, capacity: bufferCapacity, size: &count)
        }
        size = count
        return status
    }

    // MARK: Console

    /// `Boot` and the number's four hex digits.
    private static func writeBootName(_ console: Console, _ number: UInt16) {
        console.write("Boot")
        writeNumber(console, number)
    }

    private static func writeNumber(_ console: Console, _ number: UInt16) {
        var digits = InlineArray<4, UInt8>(repeating: 0)
        for i in 0..<4 {
            let digit = UInt8(truncatingIfNeeded: (number >> UInt16(12 - 4 * i)) & 0xF)
            digits[i] = digit < 10 ? UInt8(ascii: "0") + digit : UInt8(ascii: "A") + digit - 10
        }
        console.write(utf8: digits.span)
    }

    /// `boot entry: BootOrder 0003 0000 0001`.
    private static func writeOrder(_ console: Console, _ order: BootOrder) {
        console.write("boot entry: BootOrder")
        for i in 0..<order.count {
            console.write(" ")
            writeNumber(console, order.numbers[i])
        }
        console.write("\n")
    }

    /// The UCS-2 text at `range` of `bytes`, as ASCII ('?' for others, at
    /// most 80 characters).
    private static func writeUCS2(_ console: Console, _ bytes: RawSpan, _ range: Range<Int>) {
        var text = InlineArray<80, UInt8>(repeating: 0)
        var count = 0
        var offset = range.lowerBound
        while offset + 2 <= range.upperBound && count < text.count {
            let unit = UInt16(littleEndian: unsafe bytes.unsafeLoadUnaligned(fromByteOffset: offset, as: UInt16.self))
            text[count] = unit < 0x80 ? UInt8(truncatingIfNeeded: unit) : UInt8(ascii: "?")
            count += 1
            offset += 2
        }
        console.write(utf8: text.span.extracting(0..<count))
    }
}

/// Calls `body` with Boot`number`'s NUL-terminated UCS-2 variable name.
private func withBootName<R>(_ number: UInt16, _ body: (UnsafeMutablePointer<CHAR16>) -> R) -> R {
    var name = BootEntry.variableName(number)
    var span = name.mutableSpan
    return span.withUnsafeMutableBufferPointer { unsafe body($0.baseAddress!) }
}
