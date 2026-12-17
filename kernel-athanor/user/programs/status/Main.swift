// [BM] status: a Node server, the first slice of the carriage (design 03): a service endpoint, a session per client made of a Memory the
// client creates and sends with its attach call, a badge naming the session, and requests either inline (echoed) or as offsets into the
// session Memory (a status text written into the client's reply region).

import Sys

struct Session { var base: UInt64; var size: UInt64 }
nonisolated(unsafe) var sessions: (Session, Session, Session, Session) = (Session(base: 0, size: 0), Session(base: 0, size: 0), Session(base: 0, size: 0), Session(base: 0, size: 0))
nonisolated(unsafe) var ended: UInt64 = 0
nonisolated(unsafe) var message: (UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64,
                                  UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64) =
    (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)

func sessionBase(_ id: UInt64) -> UInt64 { address(of: &sessions) + (id - 1) * 16 }

/// The status text: `length` bytes of a repeating pattern a client can check.
func writeStatus(_ at: UInt64, _ length: UInt64) {
    var i: UInt64 = 0
    while i < length { store8(at + i, 0x61 + i % 26); i += 1 }
}

@_cdecl("user_main")
public func userMain(_ bootstrap: UInt64, _ unused: UInt64) {
    guard let s = startup(bootstrap) else { _ = sys(Call.threadExit, 1); while true {} }
    let service = s.extra
    let buf = address(of: &message)
    log("athanor: status: serving\n")
    while true {
        let r = sys(Call.ipcRecv, service, buf, 32)
        if r.status != 0 { continue }
        let token = r.r1, tag = r.r2, words = r.r3 & 0xffff_ffff, badge = r.r4
        if r.r3 >> 63 != 0, tag == 1 {                                                          // BADGE_GONE: the session's last handle closed
            if badge >= 1, badge <= 4, load64(sessionBase(badge) + 8) != 0 {
                _ = sys(Call.vmUnmap, s.own, load64(sessionBase(badge)), load64(sessionBase(badge) + 8))
                store64(sessionBase(badge), 0); store64(sessionBase(badge) + 8, 0)
                ended += 1
            }
            continue
        }
        switch tag {
        case Node.attach:
            // words: version, bytes, the Memory handle (travelling)
            guard words == 3, r.r3 >> 32 == 1, message.0 == 1, message.1 > 0, message.1 <= 1 << 20, message.1 & 4095 == 0 else { _ = sys(Call.ipcReply, token, buf, 0, 1); continue }
            var id: UInt64 = 1
            while id <= 4, load64(sessionBase(id) + 8) != 0 { id += 1 }
            if id > 4 { _ = sys(Call.ipcReply, token, buf, 0, 2); continue }
            let map = sys(Call.vmMap, s.own, message.2, 0, message.1, 0, Prot.read | Prot.write)
            if map.status != 0 { _ = sys(Call.ipcReply, token, buf, 0, 3); continue }
            store64(sessionBase(id), map.r1); store64(sessionBase(id) + 8, message.1)
            let b = sys(Call.badgeMint, service, id)
            if b.status != 0 { _ = sys(Call.ipcReply, token, buf, 0, 4); continue }
            message.0 = b.r1
            _ = sys(Call.ipcReply, token, buf, 1 | 1 << 8, 0)                       // tag 0, one word, and it is a handle
            _ = sys(Call.capClose, b.r1)                                           // the client holds the badge now; ours would keep the session alive
        case 4:                                                                                     // how many sessions have ended
            message.0 = ended
            _ = sys(Call.ipcReply, token, buf, 1, 0)
        case Node.inline:
            _ = sys(Call.ipcReply, token, buf, words, 0)                            // echoed
        case Node.call:
            let id = badge
            guard id >= 1, id <= 4, words == 2, load64(sessionBase(id) + 8) != 0 else { _ = sys(Call.ipcReply, token, buf, 0, 5); continue }
            let base = load64(sessionBase(id)), size = load64(sessionBase(id) + 8)
            let reqOffset = message.0 & 0xffff_ffff, reqLength = message.0 >> 32
            let repOffset = message.1 & 0xffff_ffff, repCapacity = message.1 >> 32
            guard reqOffset <= size, reqLength <= size - reqOffset, repOffset <= size, repCapacity <= size - repOffset else { _ = sys(Call.ipcReply, token, buf, 0, 6); continue }
            // the request is copied to private memory before it is read: here a single byte, the text's first letter
            guard reqLength >= 1 else { _ = sys(Call.ipcReply, token, buf, 0, 7); continue }
            let first = load8(base + reqOffset)
            let length: UInt64 = first == 0x73 ? 1000 : 0                            // "status": 1000 bytes
            guard length <= repCapacity else { _ = sys(Call.ipcReply, token, buf, 0, 8); continue }
            writeStatus(base + repOffset, length)
            message.0 = length
            _ = sys(Call.ipcReply, token, buf, 1, 0)
        default:
            _ = sys(Call.ipcReply, token, buf, 0, 9)
        }
    }
}
