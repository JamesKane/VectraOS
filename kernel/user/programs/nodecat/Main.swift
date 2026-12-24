// [BM] nodecat: a Node client for the status server. It makes the session Memory, attaches (the Memory travels in the call, a badge comes
// back in the reply), echoes a message inline, reads the status text through the session Memory and checks the bytes, and sends an
// out-of-range request that must be refused. It exits 0 when all of that holds.
import Sys

/// The Node transport's first call tags (design 03): attach a session, an inline request, a request through the session's Memory.
enum Node { static let attach: UInt64 = 1, inline: UInt64 = 2, call: UInt64 = 3 }

func run(_ bootstrap: UInt64) throws(Status) -> UInt64 {
    let service = try Startup.service(at: bootstrap)
    let memory = try Memory.create(pages: 16)
    let region = try Memory.map(memory, length: 16 * 4096, Prot.read | Prot.write)
    var m = Message()
    // attach: version 1, 64 KiB, the Memory handle as the last word
    m[0] = 1; m[1] = 16 * 4096; m[2] = memory.raw; m.count = 3; m.handleCount = 1
    if try Endpoint.call(service, tag: Node.attach, &m) != 0 { return 21 }
    if m.count != 1 || m.handleCount != 1 { return 22 }
    let session = Handle(raw: m[0])
    // inline echo
    m[0] = 0x1111; m[1] = 0x2222; m[2] = 0x3333; m.count = 3; m.handleCount = 0
    if try Endpoint.call(session, tag: Node.inline, &m) != 0 { return 30 }
    if m[0] != 0x1111 || m[1] != 0x2222 || m[2] != 0x3333 { return 31 }
    // a read through the session Memory: the request "st" at 0, a reply region at 4096
    store8(region, 0x73); store8(region + 1, 0x74)
    m[0] = 0 | 2 << 32; m[1] = 4096 | 4096 << 32; m.count = 2
    if try Endpoint.call(session, tag: Node.call, &m) != 0 { return 40 }
    if m[0] != 1000 { return 41 }
    var i: UInt64 = 0
    while i < 1000 { if load8(region + 4096 + i) != 0x61 + i % 26 { return 42 }; i += 1 }
    // a region past the end of the Memory
    m[0] = 0 | 2 << 32; m[1] = 65000 | 4096 << 32; m.count = 2
    if try Endpoint.call(session, tag: Node.call, &m) != 6 { return 50 }
    Log.write("athanor: nodecat: attach, inline echo, a 1000-byte read through the session memory, and a refused range\n")
    return 0
}

@_cdecl("user_main")
public func userMain(_ bootstrap: UInt64, _ unused: UInt64) {
    var code: UInt64 = 0
    do { code = try run(bootstrap) } catch { code = 0xe000 | UInt64(error.rawValue) }
    Process.exit(code: code)
}
