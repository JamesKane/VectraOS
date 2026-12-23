// SPDX-License-Identifier: BSD-3-Clause

import CroiRuntime
import Ld
import Node
import Sys

/// dlopen (dlfcn(2)): a C library and an Embedded Swift one from the boot
/// image's lib/, their symbols found and called, theirs calling back into
/// this program's exports and heap; what a missing library or symbol
/// answers; and who may make code: bootfs(4), for lib/ alone, and not this
/// program, whose manifest gives it no such right. (`EXPORT_DYNAMIC`: its
/// runtime is linked whole and exported.)
@main
struct DlTest {
    static func main() {
        guard let ns = Namespace.process else { return check(false, "the namespace") }
        let c = unsafe dlopen(cString("libdltest.so\0"), RTLD_NOW)
        if unsafe c == nil { sayError() }
        check(unsafe c != nil, "dlopen libdltest.so")
        if let c = unsafe c { unsafe library(c) }
        let me = unsafe dlopen(nil, RTLD_NOW)
        let own = unsafe dlsym(me, cString("dl_host_value\0"))
        check(unsafe own.map { unsafe unsafeBitCast($0, to: Initialized.self)() } == 1000, "the program's own symbols")

        let swift = unsafe dlopen(cString("/lib/libdlswift.so\0"), RTLD_NOW)
        if unsafe swift == nil { sayError() }
        check(unsafe swift != nil, "dlopen a path: libdlswift.so")
        if let swift = unsafe swift {
            let sum = unsafe dlsym(swift, cString("dl_swift_sum\0"))
            check(unsafe sum.map { unsafe unsafeBitCast($0, to: Sum.self)(10) } == 45 + 9 + 1, "Swift through Sys")
        }

        check(unsafe dlopen(cString("libnothing.so\0"), RTLD_NOW) == nil, "a missing library")
        check(unsafe dlerror() != nil, "dlerror says why")
        check(unsafe dlerror() == nil, "dlerror clears")
        if let c = unsafe c {
            let closes = unsafe (dlclose(c), dlclose(c), dlclose(c))
            check(closes == (0, 0, -1), "dlclose counts")
        }
        fresh(ns)
        rights(ns)
        print("swift: dl passed")
    }

    /// Copies as hot reload loads them: each at an address of its own, with
    /// data of its own, over the same code.
    static func fresh(_ ns: Namespace) {
        var bases: [UInt] = []
        for _ in 0..<2 {
            guard let m = try? ns.memory("/lib/libdltest.so", executable: true) else { return check(false, "libdltest.so to run") }
            let size = m.size
            guard let i = DynamicLinker.openRunnable(m.vmo, size: size, name: "libdltest.so") else {
                print("dltest: " + (DynamicLinker.takeFailure() ?? "?"))
                return check(false, "a fresh copy")
            }
            let up = DynamicLinker.symbol("dl_count", in: i)
            check(up.map { unsafe unsafeBitCast($0, to: Initialized.self)() } == 1, "a fresh copy runs, its data its own")
            bases.append(DynamicLinker.libraries[i].base)
        }
        check(bases.count == 2 && bases[0] != bases[1], "each copy at an address of its own")
    }

    /// Who may make memory run, and what of it can be written.
    static func rights(_ ns: Namespace) {
        guard let m = try? ns.memory("/lib/libdltest.so", executable: true) else { return check(false, "a library to run") }
        let size = m.size
        guard let info = try? Sys.Memory.info(m.vmo) else { return check(false, "its size") }
        let length = info.pages * 4096
        check(!info.resizable && !info.paged && size <= length, "a library's memory is whole and stays so")
        check((try? Sys.Memory.map(m.vmo, length: length, Prot.read | Prot.write)) == nil, "it can't be mapped to write")
        check((try? m.vmo.duplicate(Rights.mapRead | Rights.mapWrite)) == nil, "no handle to it that writes can be made")
        // The files elsewhere in the image, and one of lib/ that wasn't asked for to run.
        check(denied(ns, "/bin/cat") && denied(ns, "/boot/etc/drivers") && denied(ns, "/boot/bin/cat"), "a file elsewhere in the image is refused")
        check(!denied(ns, "/boot/lib/libdltest.so"), "and one of lib/ is not")
        guard let plain = try? ns.memory("/lib/libdlswift.so", executable: false) else { return check(false, "a library to read") }
        check((try? Sys.Memory.map(plain.vmo, length: 4096, Prot.read | Prot.exec)) == nil, "asked for to read, it can't be run")
        // This program has no right to make code, whatever it is made from.
        var word: UInt64 = 0
        let made: Status? = withUnsafeBytes(of: &word) { b in
            do throws(Status) { _ = unsafe try Sys.Memory.runnable(copying: b.baseAddress!, length: 8); return nil } catch { return error }
        }
        check(made?.rawValue == Status.noRights.rawValue, "a program without the right can't make code")
        guard let data = try? Sys.Memory.create(pages: 1) else { return check(false, "a page") }
        check((try? Sys.Memory.map(data, length: 4096, Prot.read | Prot.exec)) == nil, "nor run its own data")
        guard let at = try? Sys.Memory.map(data, length: 4096, Prot.read | Prot.write) else { return check(false, "a page mapped") }
        check(sys(Call.vmProtect, Process.own, at, 4096, Prot.read | Prot.exec).status != 0, "nor turn a page of it into code")
    }

    /// Whether asking to run the file at `path` is refused as not allowed.
    static func denied(_ ns: Namespace, _ path: String) -> Bool {
        guard (try? ns.memory(path, executable: false)) != nil else { return false }  // there
        do throws(NamespaceError) { _ = try ns.memory(path, executable: true) } catch {
            if case .node(let e) = error, case .denied = e { return true }
        }
        return false
    }

    /// The C library: its symbols, constructor, relocations, and calls back
    /// into the program and its heap.
    static func library(_ c: UnsafeMutableRawPointer) {
        let initialized = unsafe dlsym(c, cString("dl_initialized\0"))
        let add = unsafe dlsym(c, cString("dl_add\0"))
        let name = unsafe dlsym(c, cString("dl_name\0"))
        let numbers = unsafe dlsym(c, cString("dl_numbers\0"))
        guard let initialized = unsafe initialized, let add = unsafe add, let name = unsafe name,
              let numbers = unsafe numbers else { return check(false, "dlsym") }
        check(unsafe unsafeBitCast(initialized, to: Initialized.self)() == 41, "its constructor ran")
        check(unsafe unsafeBitCast(add, to: Add.self)(2, 3) == 1005, "a call back into the program")
        check(unsafe same(unsafeBitCast(name, to: Name.self)(1), "two"), "its relative relocations")
        guard let n = unsafe unsafeBitCast(numbers, to: Numbers.self)(8) else { return check(false, "the program's heap") }
        check(unsafe n[7] == 49, "the program's heap")
        unsafe Sys.free(n)  // the same heap
        check(unsafe dlopen(cString("libdltest.so\0"), RTLD_NOW) == c, "opened again: the same")
        let missing = unsafe dlsym(c, cString("nonexistent\0"))
        check(unsafe missing == nil && dlerror() != nil, "a missing symbol")
        // RTLD_DEFAULT, ((void *)0), which Swift doesn't import: nil.
        check(unsafe dlsym(nil, cString("dl_add\0")) == add, "the global scope finds a library's")
    }

    static func cString(_ text: StaticString) -> UnsafePointer<CChar> {
        unsafe UnsafeRawPointer(text.utf8Start).assumingMemoryBound(to: CChar.self)
    }

    /// A C string's bytes are `text`'s.
    static func same(_ c: UnsafePointer<CChar>?, _ text: StaticString) -> Bool {
        guard let c = unsafe c, unsafe strlen(c) == text.utf8CodeUnitCount else { return false }
        return unsafe memcmp(c, text.utf8Start, text.utf8CodeUnitCount) == 0
    }

    /// Says dlerror's message, if there is one.
    static func sayError() {
        if let e = unsafe dlerror() { print("dltest: " + (unsafe String(cString: e))) }
    }
}

/// What the C library calls back into.
@c public func dl_host_value() -> Int32 { 1000 }

typealias Initialized = @convention(c) () -> Int32
typealias Add = @convention(c) (Int32, Int32) -> Int32
typealias Name = @convention(c) (Int32) -> UnsafePointer<CChar>?
typealias Numbers = @convention(c) (Int32) -> UnsafeMutablePointer<Int32>?
typealias Sum = @convention(c) (Int) -> Int
