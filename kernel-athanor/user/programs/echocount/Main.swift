// [BM] echocount: attaches to echod after another client has come and gone, and asks how many sessions it holds: one (its own), because
// the first client's session ended with the kernel's notice that its badge was closed.
import IPC
import EchoLib

func run(_ bootstrap: UInt64) throws(Status) -> UInt64 {
    let service = try Startup.service(at: bootstrap)
    let session = try IPCSession.attach(to: service)
    var client = TestIPC.LoudClient(session: session)
    do throws(IPCError<Never>) { if try client.shout("sessions") != "1" { return 1 } } catch { return 2 }
    Log.write("athanor: echocount: the first client's session had ended, only this one is attached\n")
    return 0
}

@_cdecl("user_main")
public func userMain(_ bootstrap: UInt64, _ unused: UInt64) {
    var code: UInt64 = 0
    do { code = try run(bootstrap) } catch { code = 0xe000 | UInt64(error.rawValue) }
    Process.exit(code: code)
}
