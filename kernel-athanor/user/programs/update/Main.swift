// [BM] update (update(8)): the installed system's files replaced on its ESP, which fatfs serves at /mnt/esp; Update.swift is the work.
import FDIO
import Node
import Sys

@_cdecl("user_main")
public func userMain(_ startup: UInt64, _ unused: UInt64) {
    var code: UInt64 = 0
    do throws(Status) {
        let started = try Startup.run(at: startup)
        let ns = Namespace.process ?? Namespace()
        sayThrough = ns
        do throws(Failure) { try Update.run(Array(started.args.dropFirst()), ns) } catch {
            say("FAILED: " + error.text)
            code = 1
        }
    } catch { code = 0xe000 | UInt64(error.rawValue) }
    Process.exit(code: code)
}
