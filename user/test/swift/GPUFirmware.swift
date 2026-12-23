// SPDX-License-Identifier: BSD-3-Clause

import GPUClient
import GPUCoreMali
import GPUDevice
import Node
import Sys

/// A board's Mali GPU with its firmware, a line a step: what its driver says
/// of the boot, a job that runs nothing, a stream that stores the time and
/// counts, a compute job whose every word is read back; then the firmware
/// halted, and only then the machine asked to reboot. A reset needn't reset
/// this GPU, so firmware that would not halt has the GPU's power cut first, and
/// if that fails too the machine stays up and says so.
@main
struct GPUFirmware {
    static func say(_ line: String) { print("gpufirmware: " + line) }

    static func lines(_ text: String?) -> [String] {
        var out: [String] = []
        for l in (text ?? "").utf8.split(separator: 0x0A) { out.append(String(decoding: l, as: UTF8.self)) }
        return out
    }

    static func starts(_ l: String, _ with: String) -> Bool { l.utf8.starts(with: with.utf8) }

    static func main() {
        guard let ns = Namespace.process else { Process.fail("no namespace") }
        var host = "", status: [String] = []
        let deadline = Clock.monotonic() + 30_000_000_000
        while status.isEmpty && Clock.monotonic() < deadline {
            for e in (try? ns.list("/devmgr/drivers")) ?? [] where starts(e.name, "mali-") { host = e.name }
            if !host.isEmpty { status = lines(ns.readText("/devmgr/drivers/" + host + "/status")) }
            if status.isEmpty { sleep(until: Clock.monotonic() + 100_000_000) }
        }
        for l in lines(ns.readText("/devmgr/power")) where !host.isEmpty && starts(l, host) { say("power: " + l) }
        var booted = false
        for l in status {
            if l.utf8.elementsEqual("firmware booted".utf8) { booted = true }
            say(l)
        }
        if host.isEmpty { say("no Mali GPU") }
        if booted {
            GPUContext.namespace = ns
            jobs()
        } else if !host.isEmpty {
            say("the firmware did not boot: no job is tried")
        }
        // (The jobs' contexts are closed: `jobs` has returned.)
        if host.isEmpty || mayReboot(ns, host) {
            var ctl = try? ns.open("/svc/machine/ctl")
            if (try? ctl?.writeText("reboot")) == nil { Process.fail("the reboot was refused") }
            return
        }
        say("NOT REBOOTING: the GPU's firmware may still run, and a reset may not stop it. Turn the board's power off")
        while true { sleep(until: Clock.monotonic() + 60_000_000_000) }
    }

    // MARK: The end

    static func mayReboot(_ ns: Namespace, _ host: String) -> Bool {
        let tree = "/devmgr/drivers/" + host
        let asked = ns.writeText(tree + "/ctl", "halt\n")
        let said = lines(ns.readText(tree + "/halted")).first ?? "no answer from its driver"
        say((asked ? "halt: " : "halt refused: ") + said)
        let may = Farewell.mayReboot(halted: starts(said, "halted: ")) { powerOff(ns, host) }
        if may { say("the GPU is stopped: rebooting") }
        return may
    }

    /// devmgr cuts the GPU's power; whether its `power` says so within 10 s.
    static func powerOff(_ ns: Namespace, _ host: String) -> Bool {
        say("the firmware did not halt: the GPU's power is cut before anything else")
        guard ns.writeText("/devmgr/ctl", "power " + host + " off\n") else {
            say("devmgr refused to cut it")
            return false
        }
        var last = ""
        let deadline = Clock.monotonic() + 10_000_000_000
        while Clock.monotonic() < deadline {
            for l in lines(ns.readText("/devmgr/power")) where starts(l, host + " ") { last = l }
            if starts(last, host + " off") {
                say("power: " + last)
                return true
            }
            sleep(until: Clock.monotonic() + 50_000_000)
        }
        say("the power is not off after 10 s: " + last)
        return false
    }

    // MARK: The jobs

    static let streamAt: UInt64 = 0x10_0000, outputAt: UInt64 = 0x20_0000
    static let wait: UInt64 = 10_000_000_000

    static func jobs() {
        do throws(CSFClientError) {
            let context = try CSFContext()
            let vm = try context.createVM().id
            let arena = try context.createBuffer(size: 16384)
            try context.bind(vm: vm, buffer: arena, size: UInt64(arena.size), address: streamAt)
            let output = try context.createBuffer(size: 4096)
            try context.bind(vm: vm, buffer: output, size: UInt64(output.size), address: outputAt)
            let group = try context.createGroup(vm: vm, ringSizes: [4096])
            let sync = try context.createSync()
            say("a context, a VM, two buffers and a group of one queue are made")

            /// One job, its counter's value waited for.
            func run(_ what: String, stream: UInt64, size: Int, value: UInt64) throws(CSFClientError) -> Bool {
                let job = GPUCSFIPC.Job(queue: 0, stream: stream, size: UInt32(size), flush: 0)
                try context.submit(group: group, jobs: [job], signals: [(sync, value)])
                if context.wait(sync: sync, value: value, timeoutNanoseconds: wait) {
                    let s = try context.groupState(group)
                    if s.state == 0 { return true }
                    say(what + ": FAILED: it ended with group state \(s.state), fatal queues \(s.fatalQueues)")
                } else {
                    let s = try? context.groupState(group)
                    say(what + ": FAILED: not done in 10 s, group state \(s?.state ?? 0xFFFF_FFFF)")
                }
                return false
            }

            guard try run("the empty job", stream: 0, size: 0, value: 1) else { return }
            say("the empty job: done, its counter raised")

            let timeAt = 4096, countAt = 4096 + 64
            let words: [UInt64] = [
                CSInstruction.mov48(0, streamAt + UInt64(timeAt)),
                CSInstruction.storeState(address: 0, state: .timestamp),
                CSInstruction.mov48(2, streamAt + UInt64(countAt)),
                CSInstruction.mov48(4, 1),
                CSInstruction.wait(mask: 0x00FF),
                CSInstruction.syncAdd64(address: 2, value: 4, errorPropagate: true),
            ]
            arena.write(words: words, at: 0)
            arena.store(UInt64(0), at: timeAt)
            arena.store(UInt64(0), at: countAt)
            guard try run("the stream", stream: streamAt, size: words.count * 8, value: 2) else { return }
            let time = arena.load(UInt64.self, at: timeAt), count = arena.load(UInt64.self, at: countAt)
            say("the stream: " + (time != 0 && count == 1 ? "done" : "FAILED") + ", its timestamp \(time), its counter \(count) of 1")

            compute(context, arena, output, run)
        } catch {
            say("the jobs: FAILED: \(error)")
        }
    }

    /// 64 invocations each write their own number.
    static func compute(_ context: CSFContext, _ arena: CSFBuffer, _ output: CSFBuffer,
                        _ run: (String, UInt64, Int, UInt64) throws(CSFClientError) -> Bool) {
        let count = 64, poison: UInt32 = 0xDEAD_BEEF
        let info = context.info
        guard let t = context.limits else { return say("the compute job: FAILED: no thread limits") }
        let request = ComputeDispatchRequest(
            shader: BringUpShader.globalIDStore(workgroupSize: Dim3(16)), grid: Dim3(UInt32(count / 16)), fau: [outputAt],
            limits: ComputeLimits(maxThreads: t.maxThreads, maxWorkgroupSize: t.maxWorkgroupSize, threadFeatures: t.threadFeatures,
                                  shaderPresent: info.shaderPresent))
        let image: ComputeDispatchImage
        do throws(DispatchError) {
            image = try ComputeDispatch.build(
                at: streamAt + 8192, capacity: 8192, request: request,
                registers: CSRegisterMap(workRegisters: Int(info.workRegisters), unpreserved: Int(info.unpreservedRegisters)),
                scoreboards: CSScoreboards(count: Int(info.scoreboards)), arch: Int(info.gpuID >> 28))
        } catch { return say("the compute job: FAILED: \(error)") }
        var i = 0
        while i < image.memory.count {
            arena.store(image.memory.load64(at: i), at: 8192 + i)
            i += 8
        }
        for k in 0..<(output.size / 4) { output.store(poison, at: 4 * k) }
        do throws(CSFClientError) {
            guard try run("the compute job", image.stream.address, image.stream.size, 3) else { return }
        } catch { return say("the compute job: FAILED: \(error)") }
        var wrong = 0, first = ""
        for k in 0..<count {
            let v = output.load(UInt32.self, at: 4 * k)
            if v != UInt32(k) {
                wrong += 1
                if first.isEmpty { first = ", word \(k) reads \(v)" }
            }
        }
        let past = output.load(UInt32.self, at: 4 * count) == poison
        say("the compute job: " + (wrong == 0 && past ? "done, \(count) words read back right" : "FAILED: \(wrong) of \(count) words wrong\(first)\(past ? "" : ", and it wrote past them")"))
    }
}
