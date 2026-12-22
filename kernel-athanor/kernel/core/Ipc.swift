// [BM] Endpoint and the four IPC calls (design 03 §1, §2): `ipc_call`, `ipc_recv`, `ipc_reply`, `ipc_reply_recv`, and `endpoint_create`
// and `badge_mint` to make them. The kernel queues calls, never data: a request is up to 32 words (256 bytes) copied from the caller's
// buffer into its own thread record, and from there into the server's buffer; the reply goes the other way. Calls on an endpoint are
// received in order. No capabilities travel yet (slice 6b), and no direct hand-off (03 §1: out of the first kernel).
//
// Who sleeps where: a caller leaves its core UNDER THE ENDPOINT'S LOCK, as a waiter does under the wait lock, so a server that sees
// its request can reply before the caller has finished blocking and still find it blocked. A receiver likewise. The user copies
// happen outside the lock (they take a domain's lock, which comes first in the order: 07 §5.2).
//
// The endpoint record (one frame): word 0 lock, 1 and 2 first and last queued call (client thread records, linked by `callNext`),
// 3 queued count, 4 queue limit, 5 and 6 first and last waiting receiver, 7 state (1 ended).
// A reply token is a capability (kind ReplyToken) in the server's table naming the caller's thread slot and generation, with the
// call's serial in the extra word: one-shot (the reply closes it), never grantable (no GRANT right), dead when the call dies.

enum IpcOutcome {
    case result(status: Status, r1: UInt64, r2: UInt64, r3: UInt64, r4: UInt64)
    case blocked
}

enum Ipc {
    static let callRight = Rights(bits: 1 << 8), replyRight = Rights(bits: 1 << 9)
    static let defaultLimit: UInt64 = 64
    private static let wLock: UInt64 = 0, wFirstCall: UInt64 = 1, wLastCall: UInt64 = 2, wCalls: UInt64 = 3, wLimit: UInt64 = 4
    private static let wFirstRecv: UInt64 = 5, wLastRecv: UInt64 = 6, wState: UInt64 = 7
    // Badge accounting (the BADGE_GONE notice): the values live on the endpoint, each with its count of live handles, in an extendible hash
    // (Badges, below) whose directory is a frame (word 8 holds its address). A value whose last handle closed keeps its entry, marked pending
    // (never lost; the entry is free again once the server has been told); word 112 counts the pending ones. A notice reaches the server as a
    // kernel message: token 0, tag `badgeGoneTag`, words with `kernelOrigin` set, and the value as the badge.
    private static let wBadgeFrame: UInt64 = 8, wNoticeCount: UInt64 = 112
    static let badgeGoneTag: UInt64 = 1
    /// Word 9: which life of the maker's index made the endpoint (`Domain.life`). An endpoint can outlive its maker, whose index, all that the
    /// arena slot says of it, is then used again.
    private static let wMaker: UInt64 = 9
    static func setMaker(_ ep: UInt64, owner: UInt64) { put(ep, wMaker, Domain.life(owner: owner)) }
    /// Whether the running domain `rec` made the endpoint itself (`false` if that has ended).
    static func made(by rec: UInt64, index: UInt64, generation: UInt64) -> Bool {
        let base = Kernel.arena(.endpoint), me = CapTable.owner(Domain.capTable(rec))
        guard case .pinned = Arena.pin(base, index, generation: generation) else { return false }
        defer { Arena.unpin(base, index) }
        return Arena.owner(base, index) == me && get(Arena.data(base, index), wMaker) == Domain.life(owner: me)
    }
    /// Live badge values an endpoint holds at most (live or pending): `Badges.limit`.
    static var badgeLimit: UInt64 { Badges.limit }

    static func create() -> UInt64? {
        guard let ep = FrameTable.alloc() else { return nil }
        guard let badges = FrameTable.alloc() else { FrameTable.free(ep); return nil }
        Crucible.writeWord(ep + wBadgeFrame * 8, badges)
        Crucible.writeWord(ep + wLimit * 8, defaultLimit)
        return ep
    }
    private static func lock(_ ep: UInt64) { unsafe CoreWorld.lock(Crucible.pointer(ep + wLock * 8)) }
    private static func unlock(_ ep: UInt64) { unsafe CoreWorld.unlock(Crucible.pointer(ep + wLock * 8)) }
    private static func badges(_ ep: UInt64) -> UInt64 { Crucible.readWord(ep + wBadgeFrame * 8) }
    private static func get(_ ep: UInt64, _ w: UInt64) -> UInt64 { Crucible.readWord(ep + w * 8) }
    private static func put(_ ep: UInt64, _ w: UInt64, _ v: UInt64) { Crucible.writeWord(ep + w * 8, v) }
    static func queued(_ ep: UInt64) -> UInt64 { get(ep, wCalls) + get(ep, wNoticeCount) }
    static func lockRecord(_ ep: UInt64) { lock(ep) }
    static func unlockRecord(_ ep: UInt64) { unlock(ep) }
    /// How many calls may wait on the endpoint (the owner of it chooses; `endpoint_configure` will).
    static func setLimit(_ ep: UInt64, _ n: UInt64) { put(ep, wLimit, n) }

    /// Appends `t` to the list headed by words `first` and `last` (linked through `callNext`).
    private static func push(_ ep: UInt64, _ first: UInt64, _ last: UInt64, _ t: UInt64) {
        Thread.setCallNext(t, 0)
        if get(ep, last) == 0 { put(ep, first, t) } else { Thread.setCallNext(get(ep, last), t) }
        put(ep, last, t)
    }
    private static func pop(_ ep: UInt64, _ first: UInt64, _ last: UInt64) -> UInt64 {
        let t = get(ep, first)
        guard t != 0 else { return 0 }
        put(ep, first, Thread.callNext(t))
        if Thread.callNext(t) == 0 { put(ep, last, 0) }
        Thread.setCallNext(t, 0)
        return t
    }

    /// The endpoint a handle names (an Endpoint handle, or a Badge: whose value is then the caller's identity), pinned. The caller unpins.
    static func resolve(_ table: UInt64, _ h: Handle, need: Rights) -> (Status, UInt64, UInt64, UInt64, UInt64)? {   // status, record, badge, index, (generation)
        switch CapTable.find(table, h, kind: nil, need: need) {
        case .status(let s): return (s, 0, 0, 0, 0)
        case .entry(let e):
            guard e.kind == .endpoint || (e.kind == .badge && need == callRight) else { return (.badHandle, 0, 0, 0, 0) }
            switch Arena.pin(Kernel.arena(.endpoint), e.index, generation: e.objectGeneration) {
            case .pinned: return (.ok, Arena.data(Kernel.arena(.endpoint), e.index), e.kind == .badge ? e.extra : 0, e.index, e.objectGeneration)
            case .gone: return (.revoked, 0, 0, 0, 0)
            case .limit: return (.limit, 0, 0, 0, 0)
            }
        }
    }

    // MARK: capabilities in messages (the last `n` words of a message are handles; `n` rides in bits 8 and 9 of the words argument)

    static func split(_ arg: UInt64) -> (words: UInt64, caps: UInt64) { (arg & 0xff, (arg >> 8) & 3) }

    /// Stages the capabilities named by the last `n` words of `t`'s message: each needs GRANT, and goes on with the rights it has here.
    private static func stage(_ t: UInt64, table: UInt64, words: UInt64, caps n: UInt64) -> Status {
        guard n <= Thread.maxCaps, n <= words else { return .invalid }
        Thread.setStagedCount(t, 0)
        var i: UInt64 = 0
        while i < n {
            let h = Handle(raw: Crucible.readWord(Thread.messageAddress(t) + (words - n + i) * 8))
            switch CapTable.find(table, h, kind: nil, need: .grant) {
            case .status(let s): return s
            case .entry(let e): Thread.stage(t, i, e)
            }
            i += 1
        }
        Thread.setStagedCount(t, n)
        return .ok
    }

    /// Installs `from`'s staged capabilities in `table`, and writes the new handles over the last words of `from`'s message.
    private static func unstage(_ from: UInt64, into table: UInt64, words: UInt64) -> Status {
        let n = Thread.stagedCount(from)
        var made: UInt64 = 0
        while made < n {
            guard let e = Thread.staged(from, made),
                  let h = CapTable.install(table, kind: e.kind, index: e.index, objectGeneration: e.objectGeneration, rights: e.rights, extra: e.extra) else {
                var j: UInt64 = 0                                                                   // the table is full: undo what was made
                while j < made { _ = CapTable.close(table, Handle(raw: Crucible.readWord(Thread.messageAddress(from) + (words - n + j) * 8))); j += 1 }
                return .noMemory
            }
            Crucible.writeWord(Thread.messageAddress(from) + (words - n + made) * 8, h.raw)
            made += 1
        }
        return .ok
    }

    // MARK: delivery

    /// Hands the request in `client`'s record to a server whose buffer is `buffer` (`capacity` words): copies it, makes the reply token in
    /// the server's table. The values the server's `ipc_recv` returns, or why not.
    private static func deliver(_ client: UInt64, toServer server: UInt64) -> (status: Status, token: UInt64, tag: UInt64, words: UInt64, badge: UInt64) {
        let words = Thread.callLen(client)
        guard words <= Thread.replyCapacity(server) else { return (.invalid, 0, 0, 0, 0) }            // its buffer is too small for this call
        let sTable = Domain.capTable(Thread.domain(server))
        let nCaps = Thread.stagedCount(client)
        if nCaps > 0 { let u = unstage(client, into: sTable, words: words); guard u == .ok else { return (u, 0, 0, 0, 0) } }
        guard UserMemory.write(Thread.domain(server), Thread.replyBuffer(server), words: words, from: Thread.messageAddress(client)) else { return (.invalid, 0, 0, 0, 0) }
        guard let token = CapTable.install(sTable, kind: .replyToken, index: Thread.selfIndex(client),
                                           objectGeneration: Thread.selfGeneration(client), rights: Rights(bits: 0), extra: Thread.callSerial(client)) else { return (.noMemory, 0, 0, 0, 0) }
        Thread.setStagedCount(client, 0)
        return (.ok, token.raw, Thread.callTag(client), words | nCaps << 32 | (Thread.faultCall(client) ? Ipc.kernelOrigin : 0), Thread.badge(client))
    }

    /// Ends `client`'s call with `status` (nobody served it): its registers get the status and it runs again. The caller has `client` in hand
    /// (out of the queue, delivering, or claimed) and gives it up here.
    private static func fail(_ client: UInt64, _ status: Status) {
        if Thread.faultCall(client) { endFault(client); return }
        Thread.setCallState(client, 0)
        Crucible.setResult(Thread.registers(client), 0, UInt64(status.rawValue))
        _ = Scheduler.wake(client)
    }

    /// Queues or serves a request already in `me`'s record. Under the endpoint lock; `me` leaves its core before it is visible.
    private static func submit(_ ep: UInt64, index: UInt64, generation: UInt64, deadline: UInt64, me: UInt64, core: Int, bypass: Bool = false) -> IpcOutcome? {
        lock(ep)
        if get(ep, wState) != 0 { unlock(ep); return .result(status: .revoked, r1: 0, r2: 0, r3: 0, r4: 0) }
        let server = pop(ep, wFirstRecv, wLastRecv)
        if server == 0 {
            guard bypass || get(ep, wCalls) < get(ep, wLimit) else { unlock(ep); return .result(status: .busy, r1: 0, r2: 0, r3: 0, r4: 0) }
            if deadline != 0 { guard deadline > Crucible.nanoseconds() else { unlock(ep); return .result(status: .timedOut, r1: 0, r2: 0, r3: 0, r4: 0) }
                Deadlines.add(core, me, deadline: deadline, kind: .call, index: index, generation: generation) }
            push(ep, wFirstCall, wLastCall, me); put(ep, wCalls, get(ep, wCalls) + 1)
            let told = WaitSets.post(ep, bits: 1)
            Thread.setCallState(me, Thread.callQueued)
            Thread.setWaitObject(me, kind: .call, index: index, generation: generation)
            Scheduler.leave(core, requeue: false, as: .blocked, ticks: 0)
            let ends = Thread.killed(me) && takeOut(ep, me, receiving: false)                      // killed as it went to sleep: out again
            unlock(ep)
            WaitSets.told(told)
            if ends { _ = Scheduler.wake(me) }
            return .blocked
        }
        Thread.setCallState(me, Thread.callDelivering)                                               // `me` and `server` are this step's: it wakes them
        Thread.setWaitObject(me, kind: .call, index: index, generation: generation)
        Scheduler.leave(core, requeue: false, as: .blocked, ticks: 0)
        unlock(ep)
        let d = deliver(me, toServer: server)                                                          // outside the lock: it takes the server's domain
        if d.status == .ok {
            let r = Thread.registers(server)
            Crucible.setResult(r, 0, 0); Crucible.setResult(r, 1, d.token); Crucible.setResult(r, 2, d.tag); Crucible.setResult(r, 3, d.words); Crucible.setResult(r, 4, d.badge)
            if !Threads.delivered(me) { fail(me, .canceled) }                                         // from here a reply, or a kill, can end `me`
        } else {
            Crucible.setResult(Thread.registers(server), 0, UInt64(d.status.rawValue))                // the server's recv fails; the client's call with it
            fail(me, d.status)
        }
        _ = Scheduler.wake(server)
        return .blocked
    }

    // MARK: the calls

    /// ipc_call(endpoint or badge, buffer, words, tag, reply words): results status, reply tag, reply words.
    static func call(me: UInt64, core: Int, handle: UInt64, buffer: UInt64, words wordsArg: UInt64, tag: UInt64, replyWords: UInt64, deadline: UInt64 = 0) -> IpcOutcome {
        let (words, caps) = split(wordsArg)
        guard words <= Thread.messageWords, replyWords <= Thread.messageWords else { return .result(status: .invalid, r1: 0, r2: 0, r3: 0, r4: 0) }
        guard let (s, ep, badge, index, generation) = resolve(Domain.capTable(Thread.domain(me)), Handle(raw: handle), need: callRight) else { return .result(status: .badHandle, r1: 0, r2: 0, r3: 0, r4: 0) }
        guard s == .ok else { return .result(status: s, r1: 0, r2: 0, r3: 0, r4: 0) }
        defer { Arena.unpin(Kernel.arena(.endpoint), index) }
        guard UserMemory.read(Thread.domain(me), buffer, words: words, to: Thread.messageAddress(me)) else { return .result(status: .invalid, r1: 0, r2: 0, r3: 0, r4: 0) }
        let st = stage(me, table: Domain.capTable(Thread.domain(me)), words: words, caps: caps)
        guard st == .ok else { return .result(status: st, r1: 0, r2: 0, r3: 0, r4: 0) }
        _ = Thread.nextCallSerial(me)
        Thread.setFaultCall(me, false)
        Thread.setCall(me, tag: tag, words: words); Thread.setBadge(me, badge); Thread.setReplyBuffer(me, buffer, words: replyWords)
        Thread.setCallEndpoint(me, ep)
        return submit(ep, index: index, generation: generation, deadline: deadline, me: me, core: core) ?? .blocked
    }

    /// ipc_recv(endpoint, buffer, capacity words): results status, token, tag, words, badge.
    static func recv(me: UInt64, core: Int, handle: UInt64, buffer: UInt64, capacity: UInt64, deadline: UInt64 = 0) -> IpcOutcome {
        guard capacity <= Thread.messageWords else { return .result(status: .invalid, r1: 0, r2: 0, r3: 0, r4: 0) }
        guard let (s, ep, _, index, generation) = resolve(Domain.capTable(Thread.domain(me)), Handle(raw: handle), need: replyRight) else { return .result(status: .badHandle, r1: 0, r2: 0, r3: 0, r4: 0) }
        guard s == .ok else { return .result(status: s, r1: 0, r2: 0, r3: 0, r4: 0) }
        defer { Arena.unpin(Kernel.arena(.endpoint), index) }
        Thread.setReplyBuffer(me, buffer, words: capacity)
        lock(ep)
        if get(ep, wState) != 0 { unlock(ep); return .result(status: .revoked, r1: 0, r2: 0, r3: 0, r4: 0) }
        if get(ep, wNoticeCount) != 0 {                                                               // a badge's last handle closed: told first, before more calls
            let value = takeNotice(ep)
            unlock(ep)
            return .result(status: .ok, r1: 0, r2: badgeGoneTag, r3: kernelOrigin, r4: value)
        }
        let client = pop(ep, wFirstCall, wLastCall)
        if client == 0 {
            if deadline == 1 { unlock(ep); return .result(status: .wouldBlock, r1: 0, r2: 0, r3: 0, r4: 0) }      // a poll: nothing queued, nobody left waiting
            if deadline != 0 { guard deadline > Crucible.nanoseconds() else { unlock(ep); return .result(status: .timedOut, r1: 0, r2: 0, r3: 0, r4: 0) }
                Deadlines.add(core, me, deadline: deadline, kind: .receive, index: index, generation: generation) }
            push(ep, wFirstRecv, wLastRecv, me)
            Thread.setWaitObject(me, kind: .receive, index: index, generation: generation)
            Scheduler.leave(core, requeue: false, as: .blocked, ticks: 0)
            let ends = Thread.killed(me) && takeOut(ep, me, receiving: true)
            unlock(ep)
            if ends { _ = Scheduler.wake(me) }
            return .blocked
        }
        put(ep, wCalls, get(ep, wCalls) - 1)
        Thread.setCallState(client, Thread.callDelivering)                                          // `client` is this step's until `delivered`
        Deadlines.drop(client)                                                                         // taken: its deadline is over
        unlock(ep)
        let d = deliver(client, toServer: me)
        if d.status != .ok { fail(client, d.status); return .result(status: d.status, r1: 0, r2: 0, r3: 0, r4: 0) }
        if !Threads.delivered(client) { fail(client, .canceled) }
        return .result(status: .ok, r1: d.token, r2: d.tag, r3: d.words, r4: d.badge)
    }

    private static func takeNotice(_ ep: UInt64) -> UInt64 {
        guard let v = Badges.takePending(badges(ep)) else { return 0 }
        put(ep, wNoticeCount, get(ep, wNoticeCount) - 1)
        return v
    }

    /// A badge handle for `value` on the endpoint was made (`made`) or closed. The last close queues a BADGE_GONE notice for the server.
    /// `false` when the endpoint holds `badgeLimit` values already, or no frame is free for its table (the handle is not made). Called by the
    /// capability table, with no lock held: a frame the table needs is taken with the endpoint's lock dropped, and the step looked at again.
    static func badgeRef(index: UInt64, generation: UInt64, value: UInt64, made: Bool) -> Bool {
        let base = Kernel.arena(.endpoint)
        guard case .pinned = Arena.pin(base, index, generation: generation) else { return true }
        let ep = Arena.data(base, index)
        var server: UInt64 = 0, spare: UInt64 = 0, ok = true, told = WaitSets.Told()
        lock(ep)
        if made {
            while true {
                switch Badges.add(badges(ep), value, spare: &spare) {
                case .done: break
                case .full: ok = false
                case .needFrame:
                    unlock(ep)                                                                         // no frame is taken under the endpoint's lock
                    spare = FrameTable.alloc() ?? 0
                    lock(ep)
                    if spare != 0 { continue }
                    ok = false
                }
                break
            }
        } else if let left = Badges.drop(badges(ep), value, keep: get(ep, wState) == 0), left == 0, get(ep, wState) == 0 {
            put(ep, wNoticeCount, get(ep, wNoticeCount) + 1)                                         // kept until the server is told: never dropped
            server = pop(ep, wFirstRecv, wLastRecv)
            if server != 0 {
                let v = takeNotice(ep), r = Thread.registers(server)
                Crucible.setResult(r, 0, 0); Crucible.setResult(r, 1, 0); Crucible.setResult(r, 2, badgeGoneTag); Crucible.setResult(r, 3, kernelOrigin); Crucible.setResult(r, 4, v)
            } else {
                told = WaitSets.post(ep, bits: 1)
            }
        }
        unlock(ep)
        WaitSets.told(told)
        if spare != 0 { FrameTable.free(spare) }
        if server != 0 { _ = Scheduler.wake(server) }
        Arena.unpin(base, index)
        return ok
    }

    /// ipc_reply(token, buffer, words, tag): the caller gets the reply and runs; the token is spent.
    static func reply(me: UInt64, token: UInt64, buffer: UInt64, words wordsArg: UInt64, tag: UInt64) -> Status {
        let (words, caps) = split(wordsArg)
        guard words <= Thread.messageWords else { return .invalid }
        let table = Domain.capTable(Thread.domain(me))
        guard case .entry(let e) = CapTable.find(table, Handle(raw: token), kind: .replyToken, need: Rights(bits: 0)) else {
            if case .status(let s) = CapTable.find(table, Handle(raw: token), kind: .replyToken, need: Rights(bits: 0)) { return s }
            return .badHandle
        }
        switch Arena.pin(Kernel.arena(.thread), e.index, generation: e.objectGeneration) {
        case .gone: _ = CapTable.close(table, Handle(raw: token)); return .revoked                       // the caller is gone: the call died with it
        case .limit: return .limit
        case .pinned: break
        }
        defer { Arena.unpin(Kernel.arena(.thread), e.index) }
        let client = Arena.data(Kernel.arena(.thread), e.index)
        switch Threads.claimCall(client, serial: e.extra) {
        case .mine: break                                                                                 // from here `client` is this step's, and its domain stays
        case .taken: return .revoked                                                                      // another thread is answering it
        case .over: _ = CapTable.close(table, Handle(raw: token)); return .revoked
        }
        let s = Thread.faultCall(client) ? faultReply(me, client, table: table, token: token, buffer: buffer, words: words, caps: caps, tag: tag)
                                         : answer(me, client, table: table, token: token, buffer: buffer, words: words, caps: caps, tag: tag)
        if s != .ok {                                                                                       // refused: the token is kept
            Threads.unclaimCall(client)
            if case .status = CapTable.find(table, Handle(raw: token), kind: .replyToken, need: Rights(bits: 0)) { abandon(e) }    // closed meanwhile: nobody else will
        }
        return s
    }

    /// A claimed call's answer: into the client's domain, then the client runs. Any status but `ok` leaves the call claimed and the token there.
    private static func answer(_ me: UInt64, _ client: UInt64, table: UInt64, token: UInt64, buffer: UInt64, words: UInt64, caps: UInt64, tag: UInt64) -> Status {
        guard words <= Thread.replyCapacity(client) else { return .invalid }                               // too big for its buffer: the token is kept
        guard UserMemory.read(Thread.domain(me), buffer, words: words, to: Thread.messageAddress(me)) else { return .invalid }
        let st = stage(me, table: table, words: words, caps: caps)
        guard st == .ok else { return st }
        let cu = unstage(me, into: Domain.capTable(Thread.domain(client)), words: words)
        guard cu == .ok else { return cu }
        guard UserMemory.write(Thread.domain(client), Thread.replyBuffer(client), words: words, from: Thread.messageAddress(me)) else { return .invalid }
        _ = CapTable.close(table, Handle(raw: token))
        Thread.setCallState(client, Thread.callNone)
        let r = Thread.registers(client)
        Crucible.setResult(r, 0, 0); Crucible.setResult(r, 1, tag); Crucible.setResult(r, 2, words | caps << 32)
        _ = Scheduler.wake(client)
        return .ok
    }

    /// A reply token was closed unanswered (its holder ended, or closed it): the caller it names is told `Canceled`. If the call is still being
    /// delivered, the delivery tells it; if it is being answered, the answer does, should it be refused.
    static func abandon(_ token: CapTable.Entry) {
        let base = Kernel.arena(.thread)
        guard case .pinned = Arena.pin(base, token.index, generation: token.objectGeneration) else { return }
        let client = Arena.data(base, token.index)
        Thread.lockCall(client)
        let mine = Thread.callSerial(client) == token.extra, s = Thread.callState(client)
        if mine, s == Thread.callTaken { Thread.setCallState(client, Thread.callAnswering) }
        if mine, s == Thread.callDelivering { Thread.setCallState(client, Thread.callDropped) }
        Thread.unlockCall(client)
        if mine, s == Thread.callTaken { fail(client, .canceled) }
        Arena.unpin(base, token.index)
    }

    /// Takes `t` out of the call queue or the receivers. `true` if it was there (and, for a call, not yet taken by a server; given `serial`,
    /// still in that wait: Thread.waitSerial).
    static func cancel(_ ep: UInt64, _ t: UInt64, receiving: Bool, serial: UInt64? = nil) -> Bool {
        lock(ep); defer { unlock(ep) }
        if let serial, Thread.waitSerial(t) != serial { return false }
        return takeOut(ep, t, receiving: receiving)
    }
    private static func takeOut(_ ep: UInt64, _ t: UInt64, receiving: Bool) -> Bool {
        let first = receiving ? wFirstRecv : wFirstCall, last = receiving ? wLastRecv : wLastCall
        var prev: UInt64 = 0, w = get(ep, first)
        while w != 0 {
            let next = Thread.callNext(w)
            if w == t {
                if prev == 0 { put(ep, first, next) } else { Thread.setCallNext(prev, next) }
                if next == 0 { put(ep, last, prev) }
                if !receiving { put(ep, wCalls, get(ep, wCalls) - 1); Thread.setCallState(t, 0) }
                Thread.setCallNext(t, 0)
                return true
            }
            prev = w; w = next
        }
        return false
    }

    /// The endpoint ends (part 2 of its destroy): every queued caller fails `Revoked`, every waiting receiver too.
    static func close(_ ep: UInt64) {
        lock(ep)
        put(ep, wState, 1)
        var callers: UInt64 = 0, receivers: UInt64 = 0
        var t = get(ep, wFirstCall)
        while t != 0 { let n = Thread.callNext(t); Thread.setCallNext(t, callers); callers = t; t = n }
        t = get(ep, wFirstRecv)
        while t != 0 { let n = Thread.callNext(t); Thread.setCallNext(t, receivers); receivers = t; t = n }
        put(ep, wFirstCall, 0); put(ep, wLastCall, 0); put(ep, wFirstRecv, 0); put(ep, wLastRecv, 0); put(ep, wCalls, 0)
        let told = WaitSets.sourceEnds(ep)
        unlock(ep)
        WaitSets.told(told)
        while callers != 0 { let n = Thread.callNext(callers); fail(callers, .revoked); callers = n }
        while receivers != 0 {
            let n = Thread.callNext(receivers)
            Crucible.setResult(Thread.registers(receivers), 0, UInt64(Status.revoked.rawValue)); _ = Scheduler.wake(receivers)
            receivers = n
        }
        Badges.free(get(ep, wBadgeFrame))
        FrameTable.free(ep)
    }
}

// MARK: faults as calls (design 10 section 5, slice 8c)
// A fault the kernel cannot fill is a call it makes for the thread, on the endpoint its domain's fault binding names: 8 words (thread id,
// kind, address, pc, sp, two syndrome words, flags), tag 0, and bit 63 of the words the server receives set (an `ipc_call` cannot set it).
// The server's reply tag is the verdict. The queue limit does not apply: a living thread has at most one such call.
extension Ipc {
    static let kernelOrigin: UInt64 = 1 << 63
    static let faultWords: UInt64 = 8
    static let pageTag: UInt64 = 2
    enum Verdict: UInt64 { case resume = 0, resumeAt, killThread, killDomain }

    /// Makes `me`'s fault a call on its domain's fault endpoint. `false` when there is nowhere to send it (none bound, or its endpoint is gone):
    /// the caller ends the domain. `true`: `me` is blocked in the call (its registers are the frame it faulted with).
    static func fault(me: UInt64, core: Int, translation: Bool, write: Bool, address: UInt64, syndrome: UInt64, kind: UInt64 = 0,
                      pager: (index: UInt64, generation: UInt64, badge: UInt64, page: UInt64)? = nil) -> Bool {
        guard let b = pager.map({ (index: $0.index, generation: $0.generation, badge: $0.badge) }) ?? Domain.faultBinding(Thread.domain(me)) else { return false }
        let base = Kernel.arena(.endpoint)
        guard case .pinned = Arena.pin(base, b.index, generation: b.generation) else { return false }
        defer { Arena.unpin(base, b.index) }
        let ep = Arena.data(base, b.index)
        let m = Thread.messageAddress(me), r = Thread.registers(me)
        Crucible.writeWord(m, Thread.selfIndex(me) | Thread.selfGeneration(me) << 24)
        Crucible.writeWord(m + 8, kind != 0 ? kind : translation ? 1 : 2)
        Crucible.writeWord(m + 16, address)
        Crucible.writeWord(m + 24, Crucible.programCounter(r))
        Crucible.writeWord(m + 32, Crucible.stackPointer(r))
        Crucible.writeWord(m + 40, syndrome); Crucible.writeWord(m + 48, 0)
        Crucible.writeWord(m + 56, write ? 1 : 0)
        _ = Thread.nextCallSerial(me)
        if let p = pager {                                                                       // a page request: the thread, the page, one page, write or not
            Crucible.writeWord(m, Thread.selfIndex(me) | Thread.selfGeneration(me) << 24)
            Crucible.writeWord(m + 8, p.page); Crucible.writeWord(m + 16, 1); Crucible.writeWord(m + 24, write ? 1 : 0)
        }
        Thread.setCall(me, tag: pager != nil ? pageTag : 0, words: pager != nil ? 4 : faultWords); Thread.setBadge(me, b.badge); Thread.setReplyBuffer(me, 0, words: 0)
        Thread.setCallEndpoint(me, ep); Thread.setStagedCount(me, 0); Thread.setFaultCall(me, true)
        if case .result = submit(ep, index: b.index, generation: b.generation, deadline: 0, me: me, core: core, bypass: true) ?? .blocked {
            Thread.setFaultCall(me, false); return false
        }
        return true
    }

    /// A fault call that cannot be answered (its endpoint ended, its server ended, its buffer is too small): the faulting domain ends.
    static func endFault(_ client: UInt64) {
        endDomain(client, code: Kernel.faultExit | Crucible.readWord(Thread.messageAddress(client) + 16))
    }

    /// Ends the domain of a client this step has in hand, then the client: its wake comes last, since the domain may be gone after it. The kill
    /// itself never reaps the domain, in which the client still counts.
    private static func endDomain(_ client: UInt64, code: UInt64) {
        Thread.setCallState(client, Thread.callNone); Thread.setFaultCall(client, false)
        Thread.setKilled(client)
        Domain.kill(Thread.domain(client), code: code)
        _ = Scheduler.wake(client)
    }

    /// The server's reply to a fault call: the tag is the verdict; an unknown verdict, capabilities or too few words are `Invalid` and keep the token.
    fileprivate static func faultReply(_ me: UInt64, _ client: UInt64, table: UInt64, token: UInt64, buffer: UInt64, words: UInt64, caps: UInt64, tag: UInt64) -> Status {
        guard caps == 0, let verdict = Verdict(rawValue: tag), words >= (verdict == .resumeAt ? 1 : 0) else { return .invalid }
        guard UserMemory.read(Thread.domain(me), buffer, words: words, to: Thread.messageAddress(me)) else { return .invalid }
        let m = Thread.messageAddress(me), r = Thread.registers(client)
        _ = CapTable.close(table, Handle(raw: token))
        if verdict == .killDomain { endDomain(client, code: words >= 1 ? Crucible.readWord(m) : 0); return .ok }
        Thread.setCallState(client, Thread.callNone); Thread.setFaultCall(client, false)
        switch verdict {
        case .resume: _ = Scheduler.wake(client)
        case .resumeAt:
            Crucible.setProgramCounter(r, Crucible.readWord(m))
            if words >= 2 { Crucible.setStackPointer(r, Crucible.readWord(m + 8)) }
            if words >= 3 { Crucible.setFirstArgument(r, Crucible.readWord(m + 16)) }
            Crucible.confineToUser(r)                                                  // a pc the machine cannot return to user mode at faults there, not here
            _ = Scheduler.wake(client)
        case .killThread:
            Thread.setExit(client, Kernel.faultExit | Crucible.readWord(Thread.messageAddress(client) + 16))             // the fault's code: a handler that ends the thread says why
            Thread.setKilled(client)
            _ = Scheduler.wake(client)                                                 // discarded by the core that picks it
        case .killDomain: break                                                        // above
        }
        return .ok
    }
}
