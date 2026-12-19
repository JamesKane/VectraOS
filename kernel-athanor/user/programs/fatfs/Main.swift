// [BM] fatfs (fatfs(4)): a FAT32 volume on a disk's partition, served as Node at its tree's root. The program's argument is the partition's path in
// its namespace (`/dev/sd2/esp`); with `--read-only` nothing is written. Nothing is ever formatted or repaired here: a partition that holds no FAT32
// volume is an error.
import Fat32
import Fat32Disk
import IPC
import Node
import Sys

func run(_ started: inout Started) throws(Status) -> UInt64 {
    var readOnly = false
    var path = ""
    for arg in started.args.dropFirst() {
        if arg == "--read-only" { readOnly = true } else { path = arg }
    }
    guard !path.isEmpty else { Log.write("athanor: fatfs: usage: fatfs [--read-only] PARTITION\n"); return 1 }
    guard let endpoint = started.take(HandleType.user0) else { return 3 }
    let ns = Namespace(&started)
    var unit = Array(path.utf8)
    while let last = unit.last, last != UInt8(ascii: "/") { unit.removeLast() }
    let dir = String(decoding: unit, as: UTF8.self)
    // The partition is waited for: blkd reads the table when the disk is first asked about.
    var data: NodeIPC.NodeClient? = nil
    var tries = 0
    while data == nil, tries < 100 {
        data = try? ns.open(path)
        if data == nil { sleep(until: Clock.monotonic() + 50_000_000); tries += 1 }
    }
    guard let channel = data, let ctl = try? ns.open(dir + "ctl") else { Log.write("athanor: fatfs: no partition " + path + "\n"); return 2 }
    var sector = 512
    for line in (ns.readText(dir + "ctl") ?? "").utf8.split(separator: 0x0A) {
        let w = line.split(separator: 0x20)
        guard w.count == 3, w[0].elementsEqual("geometry".utf8) else { continue }
        var n = 0
        for b in w[2] where b >= 0x30 && b <= 0x39 { n = n * 10 + Int(b - 0x30) }
        if n > 0 { sector = n }
    }
    let volume: Volume<NodeFatDevice>
    do throws(FatError) {
        volume = try Volume(try NodeFatDevice(data: channel, ctl: ctl, sectorSize: sector), readOnly: readOnly)
    } catch { Log.write("athanor: fatfs: no FAT32 volume on " + path + "\n"); return 4 }
    service = FatService(volume, writable: !readOnly)
    Log.write("athanor: fatfs: " + path + (readOnly ? ": read-only\n" : ": read-write\n"))
    let ipcService = IPCService(endpoint: endpoint, rootNode: 1)
    var server = NodeIPC.NodeServer(impl: FatSession())
    try? ipcService.serve(&server)
    return 0
}

@_cdecl("user_main")
public func userMain(_ startup: UInt64, _ unused: UInt64) {
    var code: UInt64 = 0
    do { var started = try Startup.run(at: startup); code = try run(&started) } catch { code = 0xe000 | UInt64(error.rawValue) }
    Process.exit(code)
}
