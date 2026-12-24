// [BM] pageuser: touches Paged and resizable memory (mem_create bits 2 and 3, mem op RESIZE). Modes by its first argument:
//   paged  user0 is a Paged memory of 4 pages whose pager is userboot; reads pages 1, 3 and 1 again: each byte is what the pager supplied, and the
//          second touch of page 1 never reaches the pager.
//   resize makes a resizable memory (2 pages, at most 8), grows it, shrinks it, grows it again (zeros, not the old page), then touches past the end.
//   self   makes a Paged memory whose pager is its own endpoint and touches it: a domain does not page its own memory.
// resize and self end in a bus-error fault call, which userboot answers by ending the domain with 0x42.
import Sys

let pageBytes: UInt64 = 4096
func map(_ memory: UInt64, pages: UInt64) -> UInt64 {
    let r = sys(Call.vmMap, Process.own, memory, 0, pages * pageBytes, 0, Prot.read | Prot.write)
    if r.status != 0 { switch r.status { case 1: log("badHandle\n"); case 2: log("noRights\n"); case 3: log("invalid\n"); case 5: log("noMemory\n"); default: let t: StaticString = "0123456789abcdef"; _ = sys(Call.logWrite, UInt64(UInt(bitPattern: unsafe t.utf8Start)) + UInt64(r.status & 15), 1); _ = sys(Call.logWrite, UInt64(UInt(bitPattern: unsafe t.utf8Start)) + UInt64(r.status >> 4 & 15), 1); log(" other\n") }; Process.exit(code: 0xa000 + UInt64(r.status)) }
    return r.r1
}

@_cdecl("user_main")
public func userMain(_ startup: UInt64, _ unused: UInt64) {
    guard let started = try? Startup.run(at: startup), started.args.count == 2 else { log("athanor: pageuser: bad start\n"); Process.exit(code: 0xa001) }
    let mode = Array(started.args[1].utf8)
    if mode == Array("paged".utf8) {
        guard let h = started.take(HandleType.user0) else { log("athanor: pageuser: no handle\n"); Process.exit(code: 0xa002) }
        let va = map(h.raw, pages: 4)
        if load8(va + pageBytes) != 0x41 { Process.exit(code: 0xa003) }
        if load8(va + 3 * pageBytes) != 0x43 { Process.exit(code: 0xa004) }
        if load8(va + pageBytes) != 0x41 { Process.exit(code: 0xa005) }
        log("athanor: pageuser: paged memory read back what its pager supplied\n")
        _ = consume h
        Process.exit(code: 0)
    } else if mode == Array("resize".utf8) {
        let m = sys(Call.memCreate, 2, 4, 8, 0)
        if m.status != 0 { Process.exit(code: 0xa010) }
        let va = map(m.r1, pages: 8)
        store8(va + pageBytes, 7)
        var r = sys(Call.mem, 0, m.r1, 4)
        if r.status != 0 || r.r1 != 2 { Process.exit(code: 0xa011) }
        if load8(va + 3 * pageBytes) != 0 || load8(va + pageBytes) != 7 { Process.exit(code: 0xa012) }      // the new page is zero, the old one kept
        r = sys(Call.mem, 0, m.r1, 1)
        if r.status != 0 || r.r1 != 4 { Process.exit(code: 0xa013) }
        r = sys(Call.mem, 0, m.r1, 3)
        if r.status != 0 || r.r1 != 1 { Process.exit(code: 0xa014) }
        if load8(va + pageBytes) != 0 { Process.exit(code: 0xa015) }                                         // grown again: not the old page
        if sys(Call.mem, 0, m.r1, 9).status == 0 { Process.exit(code: 0xa016) }                              // past its maximum
        log("athanor: pageuser: resize grew, shrank and grew again\n")
        r = sys(Call.mem, 0, m.r1, 1)
        ath_touch(va + 2 * pageBytes)                                                                  // past the end now: a bus error
        Process.exit(code: 0xa017)
    } else if mode == Array("spin".utf8) {                                      // counts in the page userboot shared (word 0), says where it mapped it (word 1)
        guard let h = started.take(HandleType.user0) else { log("athanor: pageuser: spin has no handle\n"); Process.exit(code: 0xa030) }
        let va = map(h.raw, pages: 1)
        _ = consume h
        log("athanor: pageuser: spinning\n")
        mmioWrite64(va + 8, va)
        while true { mmioWrite64(va, mmioRead64(va) &+ 1) }                                               // device accessors: volatile, so the loop is not "no side effects"
    } else if mode == Array("self".utf8) {
        let e = sys(Call.endpointCreate)
        if e.status != 0 { Process.exit(code: 0xa020) }
        let m = sys(Call.memCreate, 2, 8, 0, e.r1)
        if m.status != 0 { Process.exit(code: 0xa021) }
        let va = map(m.r1, pages: 2)
        ath_touch(va)                                                                                  // its own pager: a bus error, not a wait
        Process.exit(code: 0xa022)
    }
    Process.exit(code: 0xa0ff)
}
