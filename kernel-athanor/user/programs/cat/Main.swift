// [BM] cat: writes the files named by its arguments to the console (descriptor 1). Its namespace is its startup's: each name of the
// startup block is a mount point, its nsDir handle the service mounted there.
import FDIO
import IPC
import Node

func run(_ startup: UInt64) throws(Status) -> UInt64 {
    let started = try Startup.run(at: startup)
    var i = 0
    while i < started.names.count {
        if let h = started.take(HandleType.nsDir, argument: UInt32(i)) { try FS.mount(started.names[i], h) }
        i += 1
    }
    var failed: UInt64 = 0
    for path in started.args.dropFirst() {
        do throws(FSError) {
            let fd = try FS.open(path)
            while true {
                let bytes = try FS.read(fd, max: 4096)
                if bytes.isEmpty { break }
                FS.writeConsole(bytes)
            }
            FS.close(fd)
        } catch { failed = 1; Log.write("cat: can't read a file\n") }
    }
    return failed
}

@_cdecl("user_main")
public func userMain(_ startup: UInt64, _ unused: UInt64) {
    var code: UInt64 = 0
    do { code = try run(startup) } catch { code = 0xe000 | UInt64(error.rawValue) }
    Process.exit(code: code)
}
