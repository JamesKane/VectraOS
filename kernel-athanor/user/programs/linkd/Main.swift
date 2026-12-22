// [BM] linkd: the node's end of a cpu session (vx cpu --socket) over the virtio console, in the clear. The host sends a command record
// (CpuProtocol); the node is then the 9P2000 client of the host's tree, which it serves as Node to what it starts: rc, with the host's tree at
// /mnt/term and this program's own mounts, running the command. When rc has ended the node writes how it ended to the terminal's dev/exit.
// One session at a time; the link has no end of file, so dev/exit is the end.
import DriverHost
import IPC
import Node
import NineP
import Sys
import VirtioConsole

func say(_ text: String) { Log.write("athanor: linkd: " + text + "\n") }

func run(_ started: Startup) throws(Status) -> UInt64 {
    guard let image = started.take(HandleType.bootfs) else { return 0xe001 }
    let imageRaw = image.release()
    let bootfs = try Bootfs.map(imageRaw, me: Process.own)
    let mounts = try? Namespace(started)                                                  // they go on to what it starts
    // The console the launcher handed it (pci(3)).
    var console: VirtioConsole? = nil
    for f in DeviceResources.functions where f.vendor == 0x1af4 && (f.device == 0x1043 || f.device == 0x1003) {
        var resources = DeviceResources(f)
        console = try VirtioConsole(&resources)
        break
    }
    guard let console else { say("no virtio console, no link"); return 0 }
    let link = NineLink(console)
    nineLink = link
    say("ready")
    // The terminal's tree as Node, served on a thread of this program for every session.
    let endpoint = sys(Call.endpointCreate)
    if endpoint.status != 0 { return 4 }
    let service = IPCService(endpoint: Handle(raw: endpoint.r1), rootNode: 0)
    let serving = try Thread.spawn {
        var handler = NodeIPC.NodeServer(impl: NineSession())
        handler.connection.deferral = nineDeferral
        ipcAfterServe = { nineLaunchWaits() }
        ipcOnGone = { session, _ in if session != 0 { nineLink?.ringEnded(session: session) } }
        try? service.serve(&handler)
    }
    _ = serving.release()
    let rings = try IPCDispatcher()
    link.ringDispatcher = rings
    _ = try Thread.spawn { rings.run() }.release()
    // An argument says how many sessions it serves (the boot test's: the launch waits for them); none: for ever.
    var left = -1
    if started.args.count > 1, let n = Int(started.args[1]) { left = n }
    while left != 0 {
        if left > 0 { left -= 1 }
        guard let command = link.readCommand() else { say("a bad command record"); link.buffer = []; continue }
        say("command " + String(decoding: command, as: UTF8.self))
        do throws(NineError) { try link.start() } catch { say("no terminal tree"); link.buffer = []; continue }
        say("the terminal's tree is attached")
        let term = try service.mint(node: 0)
        // rc, with the command, in a namespace of its own: this service's mounts and the terminal's tree.
        let child = try Spawn.load(bootfs, "athanor/rc", me: Process.own, sched: Process.sched, authority: 3)
        var block = StartupBuilder()
        block.args = command.isEmpty ? ["rc"] : ["rc", "-c", String(decoding: command, as: UTF8.self)]
        block.add(HandleType.bootfs, raw: try child.give(imageRaw, rights: (1 << 8) | Rights.grant.bits))
        if let mounts { do throws(NamespaceError) { try block.mount(mounts, in: child) } catch { say("a mount can't be passed on: " + error.text) } }
        try block.mount("/mnt/term", term, in: child)
        try child.start(block)
        let code = child.exitCode()
        _ = sys(Call.capClose, child.domain)                                 // an ended program's slot in the kernel goes with its last handle
        say("rc ended with \(code)")
        // Tell the terminal how it ended, and that the session is over.
        link.lock.lock()
        let peak = link.endSession(nineDeferral)
        if peak > 1 { say("peak \(peak) reads in flight") }
        let ringed = link.takeRingStats()
        if ringed.served > 0 { say("rings answered \(ringed.served) entries, \(ringed.writes) of them writes, at most \(ringed.peakReady) ready at once") }
        do throws(NineError) {
            let (f, _) = try link.walk(["dev", "exit"])
            _ = try link.call(.topen(fid: f, mode: OpenMode.write))
            let text = code == 0 ? "" : "rc exit \(code)"
            _ = try link.call(.twrite(fid: f, offset: 0, data: Array(text.utf8)))
        } catch { say("the terminal did not take the exit") }
        // (What has come since belongs to the next session: its command may already be here.)
        link.lock.unlock()
        say("session ended")
    }
    return 0
}

@_cdecl("user_main")
public func userMain(_ startup: UInt64, _ unused: UInt64) {
    var code: UInt64 = 0
    do { let started = try Startup.run(at: startup); code = try run(started) } catch { code = 0xe000 | UInt64(error.rawValue) }
    Process.exit(code: code)
}
