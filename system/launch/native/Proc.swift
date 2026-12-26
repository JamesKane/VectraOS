// SPDX-License-Identifier: BSD-3-Clause

// /proc (proc(4)), which a manifest mounts by the name `proc`: the programs running (Programs.swift), the services' and those they
// started, over services/proc/lib's tree. It is the launcher's because the launcher has a handle to each. On a thread of its own, as `status` is.

import IPC
import Node
import Proc
import Sys

/// /proc/cpu's sampler: each core's busy time from the support page once a second while a channel is open at the file; with none it
/// waits on its bell.
final class CPUSampler: @unchecked Sendable {
    struct State {
        var gauge = CPUGauge()
        var readers = 0
    }
    let state = Locked(State())
    let bell: Handle
    let changed = Locked<(@Sendable () -> Void)?>(nil)

    init() throws(Status) { bell = try Signal.create() }

    var text: String { state.withLock { $0.gauge.text } }

    func opened() {
        let first = state.withLock { s -> Bool in s.readers += 1; return s.readers == 1 }
        if first { try? Signal.raise(bell, 1) }
    }

    func closed() {
        state.withLock { s in
            s.readers -= 1
            if s.readers == 0 { s.gauge.reset() }
        }
    }

    func run() {
        while true {
            if state.withLock({ $0.readers == 0 }) {
                guard (try? Signal.wait(bell, mask: 1)) != nil else { return }
                continue
            }
            let now = Clock.monotonic()
            var idle: [Int64] = []
            var core = 0
            while core < Load.cores { idle.append(now - Int64(bitPattern: Load.busyNanoseconds(core: core))); core += 1 }
            let moved = state.withLock { s in s.readers > 0 && s.gauge.sample(now: now, idle: idle) }
            if moved, let tell = changed.withLock({ $0 }) { tell() }
            sleep(until: now + 1_000_000_000)
        }
    }
}

/// The tree, its dispatcher and the thread that serves it, for as long as the launcher runs.
final class ProcTree: @unchecked Sendable {
    let dispatcher: IPCDispatcher
    let tree: NodeTree
    let files: ProcFiles
    let sampler: CPUSampler

    init(_ launcher: Launcher) throws(Status) {
        dispatcher = try IPCDispatcher()
        tree = NodeTree(dispatcher: dispatcher)
        files = ProcFiles(tree: tree, host: launcher.procHost())
        let sampler = try CPUSampler()
        self.sampler = sampler
        let tree = self.tree, dispatcher = self.dispatcher
        let node = tree.changing("cpu", { sampler.text }, opened: { sampler.opened() }, closed: { sampler.closed() })
        sampler.changed.withLock { $0 = { tree.ready(node) } }
        tree.text("memory", read: {
            let frames = Load.frames
            return MemoryStat.text(total: frames.total << 12, free: frames.free << 12)
        })
        try Worker { sampler.run() }
        try Worker { _ = try? dispatcher.run() }
    }

    func channel() throws(Status) -> Handle {
        let ends = try dispatcher.pair()
        try tree.serve(ends.b)
        return ends.a
    }
}

extension Launcher {
    /// The trees that a manifest may name as it does a service, with no service of that name: the launcher's own.
    static let ownTrees = ["proc"]

    /// A new channel to the tree `name` names, made the first time.
    func ownTree(_ name: String) throws(Status) -> Handle {
        guard NodeIPC.same(name, "proc") else { throw .invalid }
        return try backing.proc.withLock { p throws(Status) -> ProcTree in
            if let made = p { return made }
            let made = try ProcTree(self)
            p = made
            return made
        }.channel()
    }

    /// What /proc says and does, by the handles the launcher keeps.
    func procHost() -> ProcHost {
        ProcHost(
            processes: { [self] in
                var out: [ProcEntry] = []
                // A service, and all that is started under it, is a note group, as a job was.
                for p in runningPrograms() where p.number != 0 { out.append(ProcEntry(koid: p.number, jobs: p.above + [p.number])) }
                return out
            },
            status: { [self] number in
                guard let p = program(number) else { return nil }
                let live = (try? Domain.info(p.instance.domain))?.state == 0
                let uses = (try? Domain.usage(p.instance.domain)) ?? (nanoseconds: 0, pages: 0)
                return ProcStatus(name: p.name, state: live ? "Running" : "Moribund", userMilliseconds: uses.nanoseconds / 1_000_000,
                                  realMilliseconds: 0, memoryKiB: ((try? Domain.memory(p.instance.domain))?.share ?? 0) / 1024)
            },
            kill: { [self] number in
                guard let p = program(number) else { return false }
                return p.instance.kill()
            },
            // As the launcher's own `kill` refuses it.
            isKept: { [self] number in program(number).map { holdsRoot($0.instance) } ?? false },
            post: { [self] (number: UInt64, note: String) throws(NodeError) in
                // The one note the kernel can deliver: nothing takes another to a program from outside.
                guard NodeIPC.same(note, "kill") else { throw .unsupported }
                guard let p = program(number) else { throw .notFound }
                guard p.instance.kill() else { throw .notFound }
            })
    }

    /// Whether `instance` is the service's that holds the hardware.
    func holdsRoot(_ instance: Instance) -> Bool {
        for s in locked({ services }) where holdsRoot(s) { return s.place.running.withLock { $0 === instance } }
        return false
    }

    func program(_ number: UInt64) -> (name: String, instance: Instance)? {
        for p in runningPrograms() where p.number == number { return (p.name, p.instance) }
        return nil
    }
}
