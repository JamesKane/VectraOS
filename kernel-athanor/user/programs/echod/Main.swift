// [BM] echod: the IPC test library's server (Echo and Loud) as a service. Its endpoint arrives with its startup.
import IPC
import EchoLib

@_cdecl("user_main")
public func userMain(_ bootstrap: UInt64, _ unused: UInt64) {
    do {
        let endpoint = try Startup.run(bootstrap: bootstrap)
        var service = IPCService(endpoint: endpoint)
        var server = TestIPC.LoudServer(impl: LoudImpl())
        Log.write("athanor: echod: serving\n")
        try service.serve(&server)
    } catch { Process.exit(0xe000 | UInt64(error.rawValue)) }
}
