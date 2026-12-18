// [BM] taisced: the data volume. It finds the data disk (the last virtio block function), mounts the Taisce volume on it (formatting a blank
// disk), counts this boot in a file at the root, makes it durable and reads it back from a second mount.
import PCI
import Sys
import Taisce
import TaisceDisk
import VirtioBlk

func decimal(_ bytes: [UInt8]) -> UInt64 {
    var v: UInt64 = 0
    for b in bytes where b >= 0x30 && b <= 0x39 { v = v * 10 + UInt64(b - 0x30) }
    return v
}

func text(_ v: UInt64) -> [UInt8] { Array(String(v).utf8) }

func run(_ started: inout Started) throws(Status) -> UInt64 {
    let pci = try PCIBus(lease: Lease.root())
    var chosen: PCIFunction? = nil
    for f in pci.functions where VirtioBlk.isBlock(f) { chosen = f }
    guard let f = chosen else { return 1 }
    let disk = try VirtioBlk(bus: pci, function: f)
    if started.args.count > 1, started.args[1] == "serve" {
        guard let endpoint = started.take(HandleType.user0) else { return 3 }
        let fs: Disk
        do throws(TaisceError) { fs = try Disk.mount(DiskDevice(disk)) } catch { Log.write("athanor: taisced: could not mount\n"); return 4 }
        Log.write("athanor: taisced: serving /data\n")
        try serveVolume(fs, endpoint: endpoint)
        return 0
    }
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
    return 0
}

@_cdecl("user_main")
public func userMain(_ startup: UInt64, _ unused: UInt64) {
    var code: UInt64 = 0
    do { var started = try Startup.run(at: startup); code = try run(&started) } catch { code = 0xe000 | UInt64(error.rawValue) }
    Process.exit(code)
}
