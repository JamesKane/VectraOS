// [BM] echod: the IPC test library's server (Echo and Loud) as a service. Its endpoint arrives with its startup.
import IPC
import EchoLib

/// LoudImpl, and two texts `shout` answers from the service itself: "events" sends the caller three events, then answers how many went, and
/// "sessions" answers how many sessions the service holds.
struct ServiceImpl: TestIPC.LoudHandler {
    var loud = LoudImpl()

    mutating func shout(_ text: String) -> String {
        if text == "events" {
            guard let service = IPCService.current, let c = service.connection(for: ipcCurrent.session) else { return "none" }
            var sent = 0
            for n in 1...3 { do throws(IPCError<Never>) { try TestIPC.EchoEventSender.sendTicked(UInt32(n), label: "t" + String(n), on: c); sent += 1 } catch {} }
            return String(sent)
        }
        if text == "sessions" { return ipcLiveSessions == 1 ? "1" : ipcLiveSessions == 2 ? "2" : "many" }
        return loud.shout(text)
    }

    mutating func say(_ text: String, times: UInt32) throws(EchoError) -> String { try loud.say(text, times: times) }
    mutating func note(_ value: UInt64, loud isLoud: Bool) { loud.note(value, loud: isLoud) }
    mutating func swap(_ handle: consuming Handle) -> Handle { loud.swap(handle) }
    mutating func noted() -> UInt64 { loud.noted() }
    mutating func reflect(_ s: TestIPC.Shaped) -> TestIPC.Shaped { loud.reflect(s) }
    mutating func carry(_ c: consuming TestIPC.Carried) -> TestIPC.Carried { loud.carry(c) }
    mutating func many(_ shapes: [TestIPC.Shaped], nested: [[UInt32]], maybe: [TestIPC.Point]?) -> [TestIPC.Shaped] {
        loud.many(shapes, nested: nested, maybe: maybe)
    }
    mutating func optionals(_ text: String?, bytes: [UInt8]?, point: TestIPC.Point?, handle: consuming Handle?) -> Handle? {
        loud.optionals(text, bytes: bytes, point: point, handle: handle)
    }
    mutating func draw(_ drawing: TestIPC.Drawing, last: TestIPC.Step?) -> [TestIPC.Step] { loud.draw(drawing, last: last) }
}

@_cdecl("user_main")
public func userMain(_ bootstrap: UInt64, _ unused: UInt64) {
    do {
        let endpoint = try Startup.service(at: bootstrap)
        var service = IPCService(endpoint: endpoint)
        var server = TestIPC.LoudServer(impl: ServiceImpl())
        Log.write("athanor: echod: serving\n")
        try service.serve(&server)
    } catch { Process.exit(code: 0xe000 | UInt64(error.rawValue)) }
}
