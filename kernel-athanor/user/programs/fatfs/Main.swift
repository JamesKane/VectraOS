// [BM] fatfs (fatfs(4)): a FAT32 volume on a disk's partition, served as Node at its tree's root. The program's argument is the partition's path in
// its namespace (`/dev/sd2/esp`); with `--read-only` nothing is written. Nothing is ever formatted or repaired here: a partition that holds no FAT32
// volume is an error.
import Fat32
import Fat32Disk
import IPC
import Node
import Sys


enum Opened: ~Copyable {
    case success(Volume<NodeFatDevice>)
    case failure(UInt64)
}

/// The volume on the partition at `path` (waited for: blkd reads the table when the disk is first asked about).
func open(_ path: String, _ ns: Namespace, readOnly: Bool, waiting: Bool = true) -> Opened {
    var unit = Array(path.utf8)
    while let last = unit.last, last != UInt8(ascii: "/") { unit.removeLast() }
    let dir = String(decoding: unit, as: UTF8.self)
    var data: NodeIPC.NodeClient? = nil
    var tries = 0
    while data == nil, tries < (waiting ? 100 : 1) {
        data = try? ns.open(path)
        if data == nil, waiting { sleep(until: Clock.monotonic() + 50_000_000) }
        tries += 1
    }
    guard let channel = data, let ctl = try? ns.open(dir + "ctl") else { return .failure(2) }
    var sector = 512
    for line in (ns.readText(dir + "ctl") ?? "").utf8.split(separator: 0x0A) {
        let w = line.split(separator: 0x20)
        guard w.count == 3, w[0].elementsEqual("geometry".utf8) else { continue }
        var n = 0
        for b in w[2] where b >= 0x30 && b <= 0x39 { n = n * 10 + Int(b - 0x30) }
        if n > 0 { sector = n }
    }
    do throws(FatError) {
        return .success(try Volume(try NodeFatDevice(data: channel, ctl: ctl, sectorSize: sector), readOnly: readOnly))
    } catch { return .failure(4) }
}

/// The partition (as a path) whose FAT32 volume holds croi/bootfs.img, or "".
func bootESP(_ ns: Namespace) -> String {
    guard let disks = try? ns.list("/dev", fields: 0) else { return "" }
    var names: [String] = []
    for d in disks { names.append(d.name) }
    names.sort { Array($0.utf8).lexicographicallyPrecedes(Array($1.utf8)) }
    for disk in names where disk.utf8.starts(with: "sd".utf8) {
        for line in (ns.readText("/dev/" + disk + "/ctl") ?? "").utf8.split(separator: 0x0A) {
            let w = line.split(separator: 0x20)
            guard w.count >= 4, w[0].elementsEqual("part".utf8) else { continue }
            let name = String(decoding: w[1], as: UTF8.self)
            if name == "data" { continue }
            let path = "/dev/" + disk + "/" + name
            guard case .success(var v) = open(path, ns, readOnly: true, waiting: false) else { continue }
            if let croi = try? v.lookup(v.root, Array("croi".utf8)), croi.isDirectory, let f = try? v.lookup(croi, Array("bootfs.img".utf8)), !f.isDirectory {
                return path
            }
        }
    }
    return ""
}

func run(_ started: Startup) throws(Status) -> UInt64 {
    var readOnly = false
    var path = ""
    for arg in started.args.dropFirst() {
        if arg == "--read-only" { readOnly = true } else { path = arg }
    }
    guard !path.isEmpty else { Log.write("athanor: fatfs: usage: fatfs [--read-only] PARTITION\n"); return 1 }
    guard let endpoint = started.take(HandleType.user0) else { return 3 }
    let ns = Namespace.process ?? Namespace()
    if path == "--boot" {
        // The installed system's ESP: the FAT32 partition that holds croi/bootfs.img, found in the disks blkd serves (the first one if two do).
        var found = ""
        var waited = 0
        while found.isEmpty, waited < 100 {
            found = bootESP(ns)
            if found.isEmpty { sleep(until: Clock.monotonic() + 100_000_000); waited += 1 }
        }
        guard !found.isEmpty else { Log.write("athanor: fatfs: no partition holds croi/bootfs.img\n"); return 2 }
        path = found
    }
    let volume: Volume<NodeFatDevice>
    switch open(path, ns, readOnly: readOnly) {
    case .failure(let code): Log.write("athanor: fatfs: " + (code == 2 ? "no partition " : "no FAT32 volume on ") + path + "\n"); return code
    case .success(let v): volume = v
    }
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
    do { let started = try Startup.run(at: startup); code = try run(started) } catch { code = 0xe000 | UInt64(error.rawValue) }
    Process.exit(code: code)
}
