// SPDX-License-Identifier: BSD-3-Clause

import GPUClient
import Loinnir
import Node
import Sys
import VX

/// `gpuwindow [SECONDS]`: a window of Loinnir's to drag about on a board's desktop: upright bars, on which a window composed in pieces shows a
/// step, and a turning square. It ends when it is closed, or after SECONDS, which its title counts and the desktop's notices announce. Then it says
/// what it presented and whether Radharc sampled its frames where they lie: gpuapp (user/test/swift/GPUApp.swift) stops the GPU after it.
@main
struct GPUWindow {
    static func main() {
        let arg = Startup.current.args.dropFirst().first, seconds = arg.flatMap { Int64($0) }
        guard let ns = Namespace.process, arg == nil || seconds != nil else { Process.fail("usage: gpuwindow [SECONDS]") }
        if GPUClient.GPUContext.namespace == nil { GPUClient.GPUContext.namespace = ns }
        do throws(LoinnirError) { try show(ns, seconds) } catch { Process.fail("the window ended early: " + text(error)) }
    }

    static func text(_ e: LoinnirError) -> String {
        switch e {
        case .unsupported(let why): return why
        case .outOfMemory(let what): return "out of memory for " + what
        case .lost: return "the device is lost"
        case .window(let why): return "the window: " + why
        case .vulkan(.failed(let call, let code)): return "no GPU that renders, or it failed: " + call + " gave \(code.rawValue)"
        default: return "a call of the GPU's failed"
        }
    }

    static func notice(_ ns: Namespace, _ title: String, _ body: String) {
        if !ns.writeText("/svc/notices/post", "title=\"" + title + "\" body=\"" + body + "\" lamp=info\n") { print("gpuwindow: no notice: " + title) }
    }

    static func show(_ ns: Namespace, _ seconds: Int64?) throws(LoinnirError) {
        guard var loop = try? Loop() else { throw .unsupported("no event loop") }
        let win: WindowID
        do throws(WindowError) { win = try loop.openWindow("Loinnir", width: 480, height: 320) } catch { throw .window("Radharc opens none") }
        let gpu = try Loinnir.open(window: win)
        print("gpuwindow: on " + gpu.gpu.name + " (" + gpu.gpu.backend + ")")
        let pipeline = try gpu.pipeline(vertex: LoinnirShaders.meshVert, fragment: LoinnirShaders.meshFrag, target: .bgra8)
        // One more than the window's ring has images: a buffer is written again only once its frame is done.
        var buffers: [GPUAllocation] = []
        for _ in 0..<4 { buffers.append(try gpu.alloc(.upload, bytes: 4096)) }
        var done: [UInt64] = [0, 0, 0, 0]
        let before = sampled(ns)
        let end = seconds.map { Clock.monotonic() + $0 * 1_000_000_000 } ?? .max / 2
        if let seconds {
            notice(ns, "The desktop is yours", "Drag the windows. It ends in " + spoken(seconds) + ", when the machine restarts.")
        }
        var warned = (seconds ?? 0) <= 30, open = true, config: Configure?, titled: Int64 = -1, n = 0
        var turn: (c: Float, s: Float) = (1, 0)
        while open && Clock.monotonic() < end {
            let left = (end - Clock.monotonic() + 999_999_999) / 1_000_000_000
            if seconds != nil && left != titled {
                titled = left
                loop.setTitle(win, "Loinnir: ends in " + spoken(left))
            }
            if !warned && left <= 30 {
                warned = true
                notice(ns, "The desktop ends in 30 s", "The GPU is stopped then, and the machine restarts.")
            }
            loop.requestFrame(win)
            for e in loop.wait(until: Deadline(ns: Deadline.now.ns &+ 25_000_000)) where e.window == win {
                switch e.payload {
                case .configure(let c): config = c
                case .close: open = false
                default: break
                }
            }
            guard let config, loop.canPresent(win), let target = try gpu.frame(&loop, config) else { continue }
            let k = n % buffers.count
            try gpu.wait(done[k])
            n += 1
            // A degree a frame, begun again each whole turn so the rounding never adds up.
            turn = n % 360 == 0 ? (1, 0) : (turn.c * 0.99984770 - turn.s * 0.01745241, turn.s * 0.99984770 + turn.c * 0.01745241)
            let vertices = draw(buffers[k], turn, aspect: Float(config.pixelHeight) / Float(max(config.pixelWidth, 1)))
            var cmd = try gpu.commands()
            try cmd.render(to: target, clear: (0.08, 0.09, 0.12, 1)) { r in r.draw(pipeline, root: buffers[k].address, vertices: vertices) }
            done[k] = try gpu.submit(cmd)
            try gpu.present(&loop, config, after: done[k])
        }
        let counts = gpu.presentCounts, after = sampled(ns)
        print("gpuwindow: presented \(counts.presented) frames, dropped \(counts.dropped), copied \(counts.copied); Radharc sampled "
            + "\(after.imported - before.imported) presents where they lie and uploaded \(after.uploaded - before.uploaded) of all the windows'")
        try gpu.wait(done.max() ?? 0)
        loop.closeWindow(win)
        if gpu.gpu.backend.utf8.elementsEqual("mali".utf8) && (counts.copied != 0 || after.imported == before.imported) {
            Process.fail("the window's frames were copied")
        }
    }

    /// Eight upright bars and the square, as triangles of (position, colour) vertices; how many vertices.
    static func draw(_ buffer: GPUAllocation, _ turn: (c: Float, s: Float), aspect: Float) -> UInt32 {
        guard let at = buffer.pointer else { return 0 }
        var n = 0
        func vertex(_ x: Float, _ y: Float, _ r: Float, _ g: Float, _ b: Float) {
            let words: InlineArray<8, Float> = [x, y, 0, 1, r, g, b, 1]
            for i in 0..<8 { unsafe at.storeBytes(of: words[i], toByteOffset: n * 32 + i * 4, as: Float.self) }
            n += 1
        }
        for i in 0..<8 {
            let x0 = Float(i) / 4 - 1, x1 = x0 + 0.06
            for (x, y) in [(x0, Float(-1)), (x1, -1), (x0, 1), (x1, -1), (x1, 1), (x0, 1)] { vertex(x, y, 0.85, 0.87, 0.9) }
        }
        for (x, y) in [(Float(-0.5), Float(-0.5)), (0.5, -0.5), (-0.5, 0.5), (0.5, -0.5), (0.5, 0.5), (-0.5, 0.5)] {
            vertex((x * turn.c - y * turn.s) * aspect, x * turn.s + y * turn.c, 0.95, 0.45 + x * 0.4, 0.2 + y * 0.3)
        }
        return UInt32(n)
    }

    /// `2:05`, in minutes and seconds.
    static func spoken(_ seconds: Int64) -> String { "\(seconds / 60):" + (seconds % 60 < 10 ? "0" : "") + "\(seconds % 60)" }

    /// `images imported 3 uploaded 8` of Radharc's status.
    static func sampled(_ ns: Namespace) -> (imported: Int, uploaded: Int) {
        for l in (ns.readText("/svc/windows/status") ?? "").utf8.split(separator: 0x0A) where l.starts(with: "images imported ".utf8) {
            var n: [Int] = []
            for w in l.split(separator: 0x20) { if let v = Int(String(decoding: w, as: UTF8.self)) { n.append(v) } }
            if n.count >= 2 { return (n[0], n[1]) }
        }
        return (0, 0)
    }
}
