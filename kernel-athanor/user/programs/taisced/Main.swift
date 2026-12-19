// [BM] taisced: the data volume. It finds the data disk (the last virtio block function), mounts the Taisce volume on it (formatting a blank
// disk), counts this boot in a file at the root, makes it durable and reads it back from a second mount.
import IPC
import Node
import Sys
import Taisce
import TaisceDisk

func decimal(_ bytes: [UInt8]) -> UInt64 {
    var v: UInt64 = 0
    for b in bytes where b >= 0x30 && b <= 0x39 { v = v * 10 + UInt64(b - 0x30) }
    return v
}

func text(_ v: UInt64) -> [UInt8] { Array(String(v).utf8) }

/// A disk of blkd's tree as Taisce's blocks: its `data` file read and written at offsets.
final class Remote: @unchecked Sendable {
    let lock = Lock()
    var data: NodeIPC.NodeClient
    var ctl: NodeIPC.NodeClient
    init(data: consuming NodeIPC.NodeClient, ctl: consuming NodeIPC.NodeClient) { self.data = data; self.ctl = ctl }
}

func link(_ ns: Namespace, _ name: String) -> BlockLink? {
    guard let data = try? ns.open("/dev/" + name + "/data"), let ctl = try? ns.open("/dev/" + name + "/ctl") else { return nil }
    var probe = try? ns.open("/dev/" + name + "/ctl")
    guard let text = try? probe?.readAll() else { return nil }
    var sectors: UInt64 = 0
    let lines = String(decoding: text, as: UTF8.self).split(separator: "\n")
    for line in lines {
        let words = line.split(separator: " ")
        if words.count >= 2, words[0] == "geometry" { sectors = decimal(Array(words[1].utf8)) }
    }
    guard sectors > 0 else { return nil }
    let remote = Remote(data: data, ctl: ctl)
    return BlockLink(bytes: sectors * 512,
        read: { offset, count in remote.lock.withLock { try? remote.data.read(offset: offset, max: UInt32(count)) } },
        write: { offset, bytes in remote.lock.withLock { ((try? remote.data.write(offset: offset, bytes)) ?? 0) == UInt32(bytes.count) } },
        flush: { remote.lock.withLock { (try? remote.ctl.write(offset: 0, Array("flush".utf8))) != nil } })
}

/// The names of the disks blkd serves (`sd0`, `sd1`, ...), the last first.
func diskNames(_ ns: Namespace) -> [String] {
    var names: [String] = []
    for e in (try? ns.list("/dev")) ?? [] where e.name.hasPrefix("sd") { names.append(e.name) }
    names.sort()
    names.reverse()
    return names
}

func isBlank(_ link: BlockLink) -> Bool {
    guard let head = link.read(0, 4096) else { return false }
    for b in head where b != 0 { return false }
    return true
}

func run(_ started: inout Started) throws(Status) -> UInt64 {
    let ns = Namespace(&started)
    // The volume is on the last disk that holds one, and a disk that has nothing on it is formatted: one that holds something else is left alone.
    // (Disks are asked for in turn and only as far as needed, so a disk before the data disk is never started.)
    var chosen: BlockLink? = nil
    for name in diskNames(ns) {
        guard let d = link(ns, name) else { continue }
        if (try? FileSystem<DiskDevice>.mount(DiskDevice(d))) != nil { chosen = d; break }
        if isBlank(d) { chosen = d; break }
    }
    guard let disk = chosen else { Log.write("athanor: taisced: no disk\n"); return 1 }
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
    do { var started = try Startup.run(at: startup); code = try run(&started) } catch { code = 0xe000 | UInt64(error.rawValue) }
    Process.exit(code)
}
