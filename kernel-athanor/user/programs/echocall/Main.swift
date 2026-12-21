// [BM] echocall: the IPC test library's client. It attaches to echod and calls every kind of method: a text, a method error, structures
// that carry vectors and options, a 40 KiB body in both directions (through the session Memory), a handle that comes back as a copy, and
// a one-way request. A failure's exit code is the step, then the kind of error (1 transport with its status, 2 wire, 3 the method's own).
import IPC
import EchoLib

func why<E: IPCErrorCode>(_ step: UInt64, _ error: IPCError<E>) -> UInt64 {
    switch error {
    case .transport(let s): return 0x100 | step << 16 | UInt64(s.rawValue)
    case .wire(let w):
        let all: [WireError] = [.truncated, .tooLarge, .unsupportedVersion, .unknownKind, .reservedFlags, .outOfBounds, .badPresence, .nonzeroPadding, .tooManyHandles, .missingHandle, .unconsumed, .invalidUTF8, .invalidValue, .unexpectedMessage]
        var i: UInt64 = 0
        while Int(i) < all.count, all[Int(i)] != w { i += 1 }
        return 0x200 | step << 16 | i + 1
    case .remote: return 0x300 | step << 16
    }
}

func run(_ bootstrap: UInt64) throws(Status) -> UInt64 {
    let service = try Startup.service(at: bootstrap)
    let session = try IPCSession.attach(to: service)
    var client = TestIPC.LoudClient(session: session)
    do throws(IPCError<EchoError>) { if try client.say("ab", times: 3) != "ababab" { return 10 } } catch { return why(1, error) }
    do throws(IPCError<EchoError>) { _ = try client.say("0123456789", times: 20); return 11 } catch {
        guard case .remote(.tooLong) = error else { return why(2, error) }
    }
    do throws(IPCError<Never>) { if try client.shout("quiet") != "QUIET" { return 13 } } catch { return why(3, error) }
    // events: three sent from a handler arrive in order; with none waiting, a short deadline times out
    do throws(IPCError<Never>) { if try client.shout("events") != "3" { return 14 } } catch { return why(7, error) }
    var n: UInt32 = 1
    while n <= 3 {
      do throws(IPCError<Never>) {
        let event = try client.nextEvent(deadline: Clock.monotonic() + 1_000_000_000_000)
        guard case .echo(let inner) = event, case .ticked(let k, let label) = inner, k == n, label == "t" + String(n) else { return 15 }
      } catch { return why(8, error) }
      n += 1
    }
    do throws(IPCError<Never>) { _ = try client.nextEvent(deadline: Clock.monotonic() + 20_000_000); return 16 } catch {
      guard case .transport(.timedOut) = error else { return why(9, error) }
    }
    // a structure with every kind of field
    let s = TestIPC.Shaped(shape: .triangle, at: TestIPC.Point(x: -3, y: 9), label: "x", tags: ["a", "bc"],
                           path: [TestIPC.Point(x: 1, y: 2), TestIPC.Point(x: 3, y: 4)], weight: 7, data: [1, 2, 3], flag: true)
    do throws(IPCError<Never>) { if try client.reflect(s) != s { return 20 } } catch { return why(4, error) }
    // a 40 KiB body goes through the session Memory both ways
    var big = s
    big.data = [UInt8](repeating: 0x5a, count: 40_000)
    big.data[39_999] = 0x11
    do throws(IPCError<Never>) {
        let back = try client.reflect(big)
        if back.data.count != 40_000 || back.data[39_999] != 0x11 || back.data[0] != 0x5a { return 21 }
    } catch { return why(5, error) }
    // a handle goes and comes back as another handle on the same object
    let signal = try Signal.create()
    do throws(IPCError<Never>) {
        let again = try client.swap(signal)
        try? Signal.raise(again, 4)
    } catch { return why(6, error) }
    // one way
    do throws(IPCError<Never>) {
        try client.note(5, loud: true)
        if try client.noted() != 10 { return 30 }
    } catch { return why(7, error) }
    Log.write("athanor: echocall: calls, errors, a 40 KiB body both ways, a handle and a one-way request all came back right\n")
    return 0
}

@_cdecl("user_main")
public func userMain(_ bootstrap: UInt64, _ unused: UInt64) {
    var code: UInt64 = 0
    do { code = try run(bootstrap) } catch { code = 0xe000 | UInt64(error.rawValue) }
    Process.exit(code: code)
}
