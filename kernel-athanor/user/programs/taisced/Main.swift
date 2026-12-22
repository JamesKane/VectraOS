// [BM] taisced: the data volume. It finds the data disk (of those in /dev that may be written, the last that holds a volume or is blank), mounts
// the Taisce volume on it (formatting a blank one), counts this boot in a file at the root, makes it durable and reads it back from a second mount.
import IPC
import Node
import Sd
import Sys
import Taisce
import TaisceDisk

func decimal(_ bytes: [UInt8]) -> UInt64 {
    var v: UInt64 = 0
    for b in bytes where b >= 0x30 && b <= 0x39 { v = v * 10 + UInt64(b - 0x30) }
    return v
}

func text(_ v: UInt64) -> [UInt8] { Array(String(v).utf8) }

/// The file at `path`, a disk's `data` or a partition (sd(3)), as Taisce's blocks. A driver that restarts is SdFile's to wait for.
func link(_ ns: Namespace, _ path: String) -> BlockLink? {
    guard let file = try? SdFile(path, in: ns), file.size > 0 else { return nil }
    return BlockLink(bytes: file.size,
        read: { offset, count in try? file.read(at: offset, count: count) },
        write: { offset, bytes in (try? file.write(at: offset, bytes)) != nil },
        flush: { (try? file.flush()) != nil })
}

/// The disks in /dev (`/dev/sdF0`, ...), the last first.
func diskNames(_ ns: Namespace) -> [String] {
    var names: [String] = []
    for e in (try? ns.list("/dev")) ?? [] where e.name.hasPrefix("sd") { names.append("/dev/" + e.name) }
    names.sort()
    names.reverse()
    return names
}

/// What `name`'s `ctl` says; nil if it can't be read.
func unit(_ ns: Namespace, _ name: String) -> VolumeChoice.Unit? {
    guard let c = SdControl.read(name, in: ns) else { return nil }
    var parts: [String] = []
    for p in c.partitions where !NodeIPC.same(p.name, "data") { parts.append(p.name) }
    return VolumeChoice.Unit(readOnly: c.readOnly, partitions: parts)
}

func contents(_ ns: Namespace, _ path: String) -> VolumeChoice.Contents {
    guard let link = link(ns, path) else { return .other }
    if (try? FileSystem<DiskDevice>.mount(DiskDevice(link))) != nil { return .volume }
    guard let head = link.read(0, 4096), head.count == 4096 else { return .other }
    for b in head where b != 0 { return .other }
    return .blank
}

func run(_ started: Startup) throws(Status) -> UInt64 {
    let ns = Namespace.process ?? Namespace()
    let path = VolumeChoice.choose(diskNames(ns), unit: { unit(ns, $0) }, contents: { contents(ns, $0) }, passed: { name, seen in
        Log.write("athanor: taisced: passed over " + name + (seen == nil ? ": its ctl can't be read\n" : ": read-only\n"))
    })
    guard let path, let disk = link(ns, path) else { Log.write("athanor: taisced: no disk, /data is not served\n"); return 0 }
    let uuid: [UInt8] = [0xa7, 0x4a, 0x01, 0x00, 0xda, 0x7a, 0x4a, 0x7a, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01]
    var formatted = false
    var count: UInt64 = 0
    do throws(TaisceError) {
        var fs: FileSystem<DiskDevice>
        do throws(TaisceError) {
            fs = try FileSystem<DiskDevice>.mount(DiskDevice(disk))
        } catch {
            guard error == .notAVolume else { throw error }
            fs = try FileSystem<DiskDevice>.format(DiskDevice(disk), label: Array("athanor-data".utf8), uuid: uuid, now: Clock.now())
            formatted = true
        }
        let name = Array("boot-count".utf8)
        var ino: UInt64
        do throws(TaisceError) {
            ino = try fs.lookup(FileSystem<DiskDevice>.root, name)
            count = decimal(try fs.read(ino, offset: 0, count: 32))
        } catch {
            guard error == .notFound else { throw error }
            ino = try fs.create(FileSystem<DiskDevice>.root, name, .file, mode: 0o644, now: Clock.now())
        }
        count += 1
        try fs.truncate(ino, size: 0, now: Clock.now())
        try fs.write(ino, offset: 0, text(count), now: Clock.now())
        try fs.sync()
        _ = consume fs
        // a second mount reads what the first made durable
        var again = try FileSystem<DiskDevice>.mount(DiskDevice(disk))
        let back = decimal(try again.read(try again.lookup(FileSystem<DiskDevice>.root, name), offset: 0, count: 32))
        guard back == count else { return 2 }
    } catch { Log.write("athanor: taisced: a Taisce error\n"); return 0xf000 }
    Log.write("athanor: taisced: " + (formatted ? "formatted a blank disk, " : "mounted the volume, ") + "boot " + String(count) + "\n")
    guard started.args.count > 1, started.args[1] == "serve" else { return 0 }
    guard let endpoint = started.take(HandleType.user0) else { return 3 }
    let fs: Disk
    do throws(TaisceError) { fs = try Disk.mount(DiskDevice(disk)) } catch { Log.write("athanor: taisced: could not mount\n"); return 4 }
    Log.write("athanor: taisced: serving /data\n")
    try serveVolume(fs, endpoint: endpoint)
    return 0
}

@_cdecl("user_main")
public func userMain(_ startup: UInt64, _ unused: UInt64) {
    var code: UInt64 = 0
    do { let started = try Startup.run(at: startup); code = try run(started) } catch { code = 0xe000 | UInt64(error.rawValue) }
    Process.exit(code: code)
}
