// [BM] status: a Node server, the first slice of the carriage (design 03): a service endpoint, a session per client made of a Memory the
// client creates and sends with its attach call, a badge naming the session, and requests either inline (echoed) or as offsets into the
// session Memory (a status text written into the client's reply region). The session ends with the kernel's BADGE_GONE notice.
import Sys

/// The Node transport's first call tags (design 03): attach a session, an inline request, a request through the session's Memory.
enum Node { static let attach: UInt64 = 1, inline: UInt64 = 2, call: UInt64 = 3 }

nonisolated(unsafe) var sessionTable: (UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64) = (0, 0, 0, 0, 0, 0, 0, 0)
nonisolated(unsafe) var ended: UInt64 = 0

func sessionBase(_ id: UInt64) -> UInt64 { address(of: &sessionTable) + (id - 1) * 16 }

/// The status text: `length` bytes of a repeating pattern a client can check.
func writeStatus(_ at: UInt64, _ length: UInt64) {
    var i: UInt64 = 0
    while i < length { store8(at + i, 0x61 + i % 26); i += 1 }
}

/// What `serve` answers a call with: a tag, and the words already in the message.
func refuse(_ token: consuming ReplyToken, _ tag: UInt64, _ m: inout Message) {
    m.count = 0; m.handleCount = 0
    try? Endpoint.reply(token, tag: tag, &m)
}

func serve(_ service: borrowing Handle) throws(Status) {
    var m = Message()
    while true {
        let got: Received
        do { got = try Endpoint.receive(service, into: &m) } catch { continue }
        let badge = got.badge
        if got.fromKernel {                                                                 // BADGE_GONE: the session's last handle closed
            if got.tag == 1, badge >= 1, badge <= 4, load64(sessionBase(badge) + 8) != 0 {
                try? Memory.unmap(load64(sessionBase(badge)), length: load64(sessionBase(badge) + 8))
                store64(sessionBase(badge), 0); store64(sessionBase(badge) + 8, 0)
                ended += 1
            }
            continue
        }
        switch got.tag {
        case Node.attach:
            // words: version, bytes, the Memory handle (travelling)
            guard m.count == 3, m.handleCount == 1, m[0] == 1, m[1] > 0, m[1] <= 1 << 20, m[1] & 4095 == 0 else { refuse(got.token, 1, &m); continue }
            let memory = Handle(raw: m[2])
            var id: UInt64 = 1
            while id <= 4, load64(sessionBase(id) + 8) != 0 { id += 1 }
            if id > 4 { refuse(got.token, 2, &m); continue }
            let size = m[1]
            guard let base = try? Memory.map(shared: memory, length: size, Prot.read | Prot.write) else { refuse(got.token, 3, &m); continue }
            store64(sessionBase(id), base); store64(sessionBase(id) + 8, size)
            guard let b = try? Endpoint.badge(service, value: id) else { refuse(got.token, 4, &m); continue }
            m[0] = b.raw; m.count = 1; m.handleCount = 1
            try? Endpoint.reply(got.token, tag: 0, &m)                                       // the badge goes to the client; our copy closes here
        case 4:                                                                             // how many sessions have ended
            m[0] = ended; m.count = 1; m.handleCount = 0
            try? Endpoint.reply(got.token, tag: 0, &m)
        case Node.inline:
            m.handleCount = 0
            try? Endpoint.reply(got.token, tag: 0, &m)                                       // echoed
        case Node.call:
            let id = badge
            guard id >= 1, id <= 4, m.count == 2, load64(sessionBase(id) + 8) != 0 else { refuse(got.token, 5, &m); continue }
            let base = load64(sessionBase(id)), size = load64(sessionBase(id) + 8)
            let reqOffset = m[0] & 0xffff_ffff, reqLength = m[0] >> 32
            let repOffset = m[1] & 0xffff_ffff, repCapacity = m[1] >> 32
            guard reqOffset <= size, reqLength <= size - reqOffset, repOffset <= size, repCapacity <= size - repOffset else { refuse(got.token, 6, &m); continue }
            guard reqLength >= 1 else { refuse(got.token, 7, &m); continue }
            let first = load8(base + reqOffset)
            let length: UInt64 = first == 0x73 ? 1000 : 0                                    // "status": 1000 bytes
            guard length <= repCapacity else { refuse(got.token, 8, &m); continue }
            writeStatus(base + repOffset, length)
            m[0] = length; m.count = 1; m.handleCount = 0
            try? Endpoint.reply(got.token, tag: 0, &m)
        default:
            refuse(got.token, 9, &m)
        }
    }
}

@_cdecl("user_main")
public func userMain(_ bootstrap: UInt64, _ unused: UInt64) {
    do {
        let service = try Startup.service(at: bootstrap)
        Log.write("athanor: status: serving\n")
        try serve(service)
    } catch { Process.exit(code: 0xe000 | UInt64(error.rawValue)) }
}
