// [BM] A client's own tree (`export per-client` in Croi): the same nodes for all, its windows marked as its own.
import IPC
import Node
import Radharc
import Sys
import UICore

func promptFile(_ state: State, _ tree: NodeTree, client: String, unlocks: Bool) {
    var node: TreeNode? = nil
    node = tree.stream("prompt", NodeStream(perChannel: {
      let ask = PromptAsk(tree: tree, node: node)
      return NodeStreamChannel(take: { max in
        state.lock.withLock { () -> [UInt8]? in
          guard ask.id != 0, !ask.read else { return [] }  // nothing asked, or the answer read
          guard let reply = ask.reply else { return nil }
          ask.read = true
          return Array(reply.prefix(max))
        }
      }, write: { (bytes: [UInt8]) throws(NodeError) -> UInt32? in
        let refusal = state.lock.withLock { () -> String? in
          guard ask.id == 0 else { return "one question an open" }
          do throws(PromptRefusal) {
            let q = try PromptQuestion(parsing: bytes, id: state.scene.newPromptID(), asker: client)
            // Only the lock's holder asks to unlock (D118).
            if q.kind == .unlock && !unlocks { return "ask=unlock is the lock's holder's" }
            ask.id = q.id
            state.asks.append(ask)
            state.asked += 1
            state.scene.ask(q, now: Clock.monotonic())
            return nil
          } catch {
            return error.reason
          }
        }
        if let refusal {
          print("radharc: prompt: \(client): \(refusal)")
          throw .invalid
        }
        state.wake()
        return UInt32(bytes.count)
      }, closed: {
        // Closed unanswered: withdrawn.
        state.lock.withLock {
          guard ask.id != 0, ask.reply == nil else { return }
          state.asks.removeAll { $0 === ask }
          state.scene.withdraw(ask.id, now: Clock.monotonic())
        }
        state.wake()
      })
    }))
  }
  // Each client's own tree (`export per-client`): the same nodes for all,

/// A client's tree: `grants` are what its manifest allows (prompt, chooser, layout, shortcuts, capture, clipboard, lock, shell, manage).
func populate(_ state: State, _ tree: NodeTree, _ ns: Namespace, client: String, grants: [String], inputs: String, display: String, admitted: String) {
    func granted(_ g: String) -> Bool { grants.contains { same($0, g) } }
    let prompt = granted("prompt"), chooser = granted("chooser")
    // `manage`: the windows of every client are seen and worked on, and the desk's verbs and theme are the client's;
    // `shell`: it may take the desktop's or a panel's role; `capture`: it reads the screen's pixels (`pixel`) as well.
    let manage = granted("manage"), shell = granted("shell"), capture = granted("capture")
    tree.text("status", read: {
      return state.lock.withLock { () -> String in
        var out = "screen \(state.scene.width)x\(state.scene.height)\ndisplay " + display
        out += "\n" + state.scaleStatus()
        out += "input \(inputs)\n"
        out += timing(state, admitted)
        out += "windows \(state.windows.count)\n" + popupsText(state.scene)
        out += "focused \(state.scene.focused)\nframes \(state.frames)\n"
        out += "pointer \(state.scene.pointer.x) \(state.scene.pointer.y)\nkeys \(state.keys) pointer events \(state.pointer) buttons \(state.buttons)\n"
        out += (state.kit?.summary ?? "")
        out += state.inputLosses
        out += "prompts \(state.scene.prompts.queue.count) asked \(state.asked) ignored \(state.scene.prompts.ignored)\n"
        out += "clip commits \(state.clip.commits) refused \(state.clipRefused) fed \(state.clipFeed.fed)\n"
        out += "drags \(state.drags) drops \(state.drops)\n"
        out += "clocks \(state.scene.windows.filter { $0.clock != nil }.count) frames \(state.clockFrames)\n"
        out += "meters \(state.windows.filter { $0.meterOn }.count)\n"
        out += (state.idle ? "idle\n" : "active\n")
        out += "workspace \(state.scene.current) of \(state.scene.spaces.count)\n"
        out += "layouts \(state.desk.layouts.isEmpty ? "-" : state.desk.layouts.joined(separator: " "))"
        out += " refused \(state.desk.refused) failed \(state.desk.failed) replaced \(state.desk.replaced)\n"
        out += "missed \(state.missedFrames) frames\n"
        out += "switch \(state.desk.switchFrames) frames switches \(state.desk.switches)\n"
        out += "shortcuts \(state.desk.holders.count) chords \(state.desk.chords.count) pressed \(state.desk.chordsPressed)\n"
        out += "capture \(state.desk.captors.count) holders frames \(state.captured)\n"
        out += "lock \(state.scene.locked ? "locked" : "unlocked") ready \(state.lockChannels.filter { $0.ready }.count)"
        out += " locks \(state.locks) unlocks \(state.unlocks) attentions \(state.attentions)\n"
        out += "theme switch \(state.themeSwitchFrames) frames switches \(state.themeSwitches)\n"
        out += "key draw \(state.keyDraw.last / 1000) us most \(state.keyDraw.most / 1000) us shown \(state.keyDraw.frames) frames"
        out += " most \(state.keyDraw.mostFrames) timed \(state.keyDraw.timed)\n"
        out += mailboxStatus(state)
        out += (state.firstShown.map { "first frame at \($0.at) \($0.title)\n" } ?? "")
        out += "renderer cpu\n"
        return out
      }
    })
    // D114: whether someone is at the desktop, and the pacing, each read
    // when it changes.
    let idle = tree.changing("idle", { state.lock.withLock { state.idle ? "idle\n" : "active\n" } })
    let pacing = tree.changing("pacing", { state.lock.withLock { "p99 \(state.pacingShown)\n" } })
    // Who holds `capture` now, by name, read when it changes: Deskbar's lamp (D175, D210).
    let capturing = tree.changing("capturing", { state.lock.withLock { state.desk.capturingText() } })
    state.lock.withLock { state.watchers.append((tree, idle, pacing, capturing)) }
    if prompt { promptFile(state, tree, client: client, unlocks: granted("lock")) }
    state.desk.themes?.attach(tree, manage: manage)
    // The lock screen (D118): its holder says it can unlock (`ready`),
    // reads `locked` or `unlocked` at each change, and `unlock`s.
    if granted("lock") {
      let node = tree.stream("lock", NodeStream(perChannel: { lockChannel(state, client: client) }))
      state.lock.withLock { state.lockNodes.append((tree, node)) }
    }
    // Workspaces (D116): `workspaces` a line each, `ctl` the verbs as
    // words; `layout` registers a layout, `shortcuts` is gated.
    tree.text("workspaces", read: { state.lock.withLock { workspacesText(state) } })
    tree.text("ctl", read: { "" }, write: { (text: String) throws(NodeError) in
      guard manage else { throw .denied }
      guard state.lock.withLock({ deskVerb(text, state) }) else { throw .invalid }
    })
    // Layouts, shortcuts and the chooser aren't served yet: a connection made there closes.
    func notServed(_ name: String) {
      tree.service(name) { (channel: consuming Handle) throws(Status) in throw .unsupported }
    }
    if granted("layout") { notServed("layout") }
    if granted("shortcuts") { notServed("shortcuts") }
    if capture { gated(tree, "capture", client: client, ns, state) { serveCapture($0, client, recorded: $1, state) } }
    // The clipboard's entries for the shell's history (D117): each
    // committed after the channel opened that isn't secret.
    if granted("clipboard") {
      let node = tree.stream("clipboard", NodeStream(perChannel: { clipFeedChannel(state) }))
      state.lock.withLock { state.clipReaders.append((tree, node)) }
    }
    if chooser { notServed("chooser") }
    // The clipboard: `snarf` its text, `clip` its representations (only
    // those the client may read), `clip/new` a whole entry.
    tree.stream("snarf", NodeStream(perChannel: { clipChannel(state, client: client, reads: .text, writes: true) }))
    tree.stream("clip/new", NodeStream(perChannel: { clipChannel(state, client: client, reads: .nothing, writes: false) }))
    // Drag and drop: `drag` starts one, `drop` has what was dropped on
    // one of the client's windows, until that window's next input.
    tree.stream("drag", NodeStream(perChannel: { dragChannel(state, client: client) }))
    let dropShown = ClipShown()
    tree.refresh("drop") {
      func has(_ names: [String], _ n: String) -> Bool { names.contains { $0.utf8.elementsEqual(n.utf8) } }
      let names = state.lock.withLock { () -> [String] in
        guard let d = state.dropped, let w = state.scene.window(d.window), w.owner.utf8.elementsEqual(client.utf8) else { return [] }
        return d.entry.representations.map { $0.name }
      }
      for n in dropShown.names where !has(names, n) {
        if let node = tree.node("drop/" + n) { tree.remove(node) }
      }
      for n in names where !has(dropShown.names, n) {
        tree.stream("drop/" + n, NodeStream(perChannel: { dropChannel(state, client: client, name: n) }))
      }
      dropShown.names = names
    }
    let shown = ClipShown()
    tree.refresh("clip") {
      func has(_ names: [String], _ n: String) -> Bool { names.contains { $0.utf8.elementsEqual(n.utf8) } }
      let names = state.lock.withLock { () -> [String] in
        state.clip.expire(now: Clock.monotonic())
        return state.scene.mayRead(client: client) ? state.clip.names : []
      }
      for n in shown.names where !has(names, n) {
        if let node = tree.node("clip/" + n) { tree.remove(node) }
      }
      for n in names where !has(shown.names, n) {
        tree.stream("clip/" + n, NodeStream(perChannel: { clipChannel(state, client: client, reads: .named(n), writes: nil) }))
      }
      shown.names = names
    }
    tree.text("list", read: {
      state.lock.withLock { () -> String in
        // (Views aren't windows: they show only inside one.)
        var out = ""
        for w in state.scene.windows where !w.isView && (manage || same(w.owner, client)) {
          out += "\(w.id) \(w.content.x) \(w.content.y) \(w.content.width) \(w.content.height) \(w.id == state.scene.focused ? "focused" : "-") \(w.title)\n"
        }
        return out
      }
    })
    // `pixel` is the screen's contents, a capture's: only where the manifest grants `capture`. One pixel, or an area's samples read
    // under one hold of the lock, so all of them come from one frame, the one numbered in the first line.
    if capture { tree.text("pixel", read: {
      state.lock.withLock {
        let p = state.probe
        if p.cols > 0 { return areaText(state, p) }
        guard p.x >= 0, p.y >= 0, p.x < state.scene.width, p.y < state.scene.height else { return "outside\n" }
        if state.shadowSecurity.hidesPixel(p.x, p.y, locked: state.scene.locked, panel: state.scene.promptLayout?.panel) {
          return "000000\n"
        }
        // What the output shows, read back from where the frame was copied to (never the composed copy, which a
        // frame not yet copied or lost on the way would leave right); black before the first frame is shown.
        return hexColor(state.framebuffer.shown(x: p.x, y: p.y) ?? 0) + "\n"
      }
    }, write: { (text: String) throws(NodeError) in
      var words: [Int] = []
      for w in text.utf8.split(whereSeparator: { $0 == 0x20 || $0 == 0x0A }) {
        guard w.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }), w.count <= 6 else { throw .invalid }
        words.append(w.reduce(0) { $0 * 10 + Int($1 - 0x30) })
      }
      if words.count == 2 {
        state.lock.withLock { state.probe = (words[0], words[1], 0, 0, 0, 0) }
        return
      }
      // An area and how many samples across and down: at most `pixelSamples`, inside the screen.
      guard words.count == 6, words[2] > 0, words[3] > 0, words[4] > 0, words[5] > 0, words[4] <= words[2], words[5] <= words[3],
        words[4] * words[5] <= pixelSamples
      else { throw .invalid }
      let fits = state.lock.withLock { words[0] + words[2] <= state.scene.width && words[1] + words[3] <= state.scene.height }
      guard fits else { throw .invalid }
      state.lock.withLock { state.probe = (words[0], words[1], words[2], words[3], words[4], words[5]) }
    }) }
    tree.service("compositor") { (channel: consuming Handle) throws(Status) in
      try state.dispatcher.add(RadharcIPC.CompositorServer(channel: channel, impl: CompositorSession(state: state, client: client, shell: shell)))
    }
    tree.service("windows") { (channel: consuming Handle) throws(Status) in try serveWindows(state, channel, client: client, manage: manage) }
}
