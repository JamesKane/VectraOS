// SPDX-License-Identifier: BSD-3-Clause

// bin/radharc (D107, after todhchai's M4c and desktop.md §1): the
// compositor, CPU-composited on the boot framebuffer. It owns the
// framebuffer: the console becomes its first client through the console's
// `handoff`, and draws into a window from then on. It composes into a
// shadow in memory and copies only the damage to the write-combining
// framebuffer (slow to read, fast to write in runs), and serves
// RadharcIPC: windows, each its own channel, images in clients' VMOs with
// acquire and release counters, layers presented for a configure. It reads
// kbdfs's /dev/kbd and the mouse's /dev/mouse and routes them: keys to the
// focused window's ring, the pointer to the cursor, to window management
// (lib's Scene) and to the window under it, in its own coordinates. Its
// decorations are drawn from the theme in force (D107), Platinum Indigo
// unless another is loaded: it serves the theme tree (ThemeTree, below).
//
// Frames (M4d): nothing is composed when it changes. A change (a present,
// the pointer, a move) adds to the work counter, and the latch thread,
// waiting on it, latches at the next vblank, which it sleeps to (D27:
// there is no display timeline): its own `VblankClock`, moved onto the
// display's latches where the driver says when they are (D214), and 60 Hz
// of its own where there is none. It latches
// `latchLead` before the vblank, so that what it composes is out by the
// vblank: it takes each window's oldest present whose images are drawn
// (their acquire counters read, never waited on), or a mailbox window's
// newest drawn (D184, Presents.swift), composes the damage once, copies it
// out, and sends each of those windows a `frame`: when it was shown, the
// next vblank, its credit back. A window may queue its latency's worth of
// presents (1 to 3). A hidden one's are latched about
// once a second. With nothing changing, it never wakes.
//
// Its tree, each client's own (`export per-client`: the launcher names the
// client): `status` (with the latch's timing), `list` (a line a window,
// bottom to top: id, x, y, width, height, focused, title), `windows`
// (RadharcIPC.Windows: the list and its verbs, to any number of
// subscribers), `pixel` (write "X Y", read the composed pixel there as
// RRGGBB: tests look at the screen through it), `compositor`
// (RadharcIPC.Compositor) and `theme`, the one theme tree mounted.
//
// The trusted prompt (D111): a client whose manifest says `grant windows
// prompt` has `prompt` too, a stream each open of which asks one
// question (lib's Prompt): its write, the question; its read, waiting,
// the answer; its close before then, the question withdrawn. Only
// /dev/kbd's and /dev/mouse's input reaches it, read here; while it is
// up, no window gets any. `pixel` reads it as black, as any capture will.
//
// The clipboard (D112, lib's Clipboard): every client's tree has `snarf`,
// its text, and `clip`, a file a representation and `new`, which takes a
// whole entry. Anyone writes; a read, or `clip`'s listing, is only for the
// client whose window is focused and has had a key or a press since.

import Console
import GlyphAtlas
import IPC
import Kbdfs
import Node
import OpenType
import Radharc
import Settings
import Sys
import Themes
import UICore

/// An image a client shares: its pixels mapped, its VMO (kept for a renderer that imports it, `GPUDevice.importHandle`: the
/// GPU renderer samples a client's GPU image in place where its device can, and uploads the mapped pixels where it can't), and
/// its counters.
final class ImageState: @unchecked Sendable {
  /// The images added so far (`Pixels.source`), counted under the state's lock.
  nonisolated(unsafe) static var sources: UInt64 = 0
  let id: UInt32
  /// What it costs its client's budget (`ImageBudget`).
  let bytes: Int
  let vmo: Handle
  let mapping: Mapping
  /// Its fence: word 0 the acquire counter (the client advances it), word 1 the release counter (Radharc does).
  let fence: Counter
  init(id: UInt32, bytes: Int, vmo: consuming Handle, mapping: consuming Mapping, fence: consuming Counter) {
    self.id = id
    self.bytes = bytes
    self.vmo = vmo
    self.mapping = mapping
    self.fence = fence
  }
}

/// A window's input ring, mapped, and the doorbell to its client.
final class InputOut: @unchecked Sendable {
  let mapping: Mapping
  var ring: InputProducer
  let doorbell: Handle
  /// The doorbell's word: in the input Memory after the ring.
  let word: UInt64
  /// The marker word, for telling a token's Memory from others.
  let marker: UInt64
  var markers: UInt64 = 0
  init?(mapping: consuming Mapping, doorbell: consuming Handle) {
    guard unsafe WindowInput.create(mapping.address), let ring = unsafe InputProducer(attaching: mapping.address) else {
      return nil
    }
    word = mapping.base + UInt64(WindowInput.doorbellOffset)
    marker = mapping.base + UInt64(WindowInput.markerOffset)
    self.ring = ring
    self.mapping = mapping
    self.doorbell = doorbell
  }

  /// Rings the client: adds to the doorbell's word and raises its Signal.
  func bell() {
    _ = ath_add64(word, 1)
    try? Signal.raise(doorbell, 1)
  }
}

/// The output on the boot framebuffer: write-combining, written in runs.
@safe final class FramebufferOut: @unchecked Sendable {
  let address: UInt
  let stride: Int
  let swap: Bool  // the framebuffer's pixels are 0x00BBGGRR
  init(_ address: UnsafeMutableRawPointer, stride: Int, swap: Bool) {
    self.address = UInt(bitPattern: address)
    self.stride = stride
    self.swap = swap
  }

  /// The pixel at (x, y) of the desk as the output last shown holds it, as 0x00RRGGBB: read back from the memory the
  /// copies went to (the boot framebuffer, or the display driver's shown image), nil where nothing was shown yet.
  func shown(x: Int, y: Int) -> UInt32? {
    let p = mmioRead32(UInt64(address) + UInt64((y * stride + x) * 4))
    return swap ? (p >> 16 & 0xFF) | (p & 0xFF00) | (p & 0xFF) << 16 : p
  }

  func copy(_ d: Radharc.Rect, from shadow: UnsafeMutablePointer<UInt32>, width: Int, secure: Bool) {
    for y in d.y..<d.maxY {
      // Device memory (a window of the root lease): one aligned word at a time.
      let dst = UInt64(address) + UInt64((y * stride + d.x) * 4)
      let src = unsafe shadow + y * width + d.x
      for x in 0..<d.width {
        let p = unsafe src[x]
        mmioWrite32(dst + UInt64(x * 4), swap ? (p >> 16 & 0xFF) | (p & 0xFF00) | (p & 0xFF) << 16 : p)
      }
    }
  }
}

/// A window's server-side state.
final class WindowState: @unchecked Sendable {
  /// How far behind its client is reading (D213).
  var flow = EventFlow()
  let id: UInt32
  var images: [ImageState] = []
  let io: InputOut
  var server: UInt64 = 0
  var pending: [RadharcIPC.Configure] = []
  /// Each configure's scale (D203), by its sequence, and whether the client asked to hear them (`acceptScaling`); the
  /// scaling of the configure in force is told once when it asks.
  var scalings: [RadharcIPC.Scaling] = []
  var lastScaling = RadharcIPC.Scaling(seq: 0, width: 0, height: 0, scale: 120)
  var aware = false
  var sendLast = false
  /// Its presents: those queued, the one on screen, its mode and latency (Presents.swift).
  var presents = WindowPresents()
  var lastLatched: Int64 = 0
  /// Presents latched since `rateStart`, for the desktop's animation (`State.lastAnimated`).
  var rateStart: Int64 = 0
  var rateCount = 0
  /// The frame-rate meter (D211): whether a window asks for one, and the counts and time of its last reading.
  var meterOn = false
  var meterLast: (taken: Int, latched: Int, at: Int64) = (0, 0, 0)
  /// The theme generation its presents are drawn in, and the one shown
  /// (D119; 0: it doesn't follow the theme).
  var drawingTheme: UInt64 = 0
  var shownTheme: UInt64 = 0
  var frames: [RadharcIPC.Frame] = []
  /// A key pressed in it not yet answered on screen: the latches then and
  /// the time, and the time to its next present (terminal key → draw).
  var keyAt: (latch: Int, time: Int64)?
  var keyDrawn: Int64?
  /// Whether a frame of it has been shown (cold start → first frame).
  var everShown = false
  var last = RadharcIPC.Configure(seq: 0, width: 0, height: 0, focused: false)
  /// Where it moved, to tell it (a window that placed itself).
  var moves: [(x: Int32, y: Int32)] = []
  /// A view's token's peer (raw; 0 for a window), kept while it lives.
  var token: UInt64 = 0
  /// The user asked to close it (M6l), to tell it.
  var closeAsked = false
  /// Its embeddings whose views are gone, to tell it.
  var viewsGone: [UInt32] = []
  /// What a drag told it, to tell it, in order.
  var drags: [DragEvent] = []
  /// File chooser results (`true` chosen, `false` cancelled) to tell it,
  /// and the chosen file's channel (raw; 0: none) until `takeChosen`.
  var chosen: [Bool] = []
  var chosenFile: UInt64 = 0
  /// Its frame as drawn for its title, focused and not (Frames.swift),
  /// and those asked of the drawer and not yet drawn.
  var templates: [FrameTemplate] = []
  var asked: [(title: String, focused: Bool, zoomable: Bool, scale: Int)] = []
  /// Its clock's faces drawn (this minute's and the next's), and the
  /// texts asked of the drawer and not yet drawn (D114).
  var clockFaces: [ClockFace] = []
  var clockAsked: [(text: String, scale: Int)] = []
  init(id: UInt32, io: InputOut) {
    self.id = id
    self.io = io
  }
  func deliver(_ e: InputEvent) {
    if io.ring.push(e) { io.bell() }
  }
  /// The prompt or the lock took the input: nothing this window had held is held.
  func takeAway() {
    if io.ring.takeAway(time: Clock.monotonic()) { io.bell() }
  }
}

@safe final class State: @unchecked Sendable {
  let lock = Lock()
  let scene: Scene
  var windows: [WindowState] = []
  var shadowAddress: UInt
  var shadow: UnsafeMutablePointer<UInt32> { unsafe UnsafeMutablePointer(bitPattern: shadowAddress)! }
  let framebuffer: FramebufferOut
  var frames = 0
  /// The last frames' damage, oldest first (at most `damageKept`): `pixel` says from which frame on an area is unchanged.
  var damaged: [(frame: Int, rect: Radharc.Rect)] = []
  /// What `pixel` reads: one pixel (`cols` 0), or `cols` by `rows` samples spread over an area.
  var probe = (x: 0, y: 0, width: 0, height: 0, cols: 0, rows: 0)
  /// Work that must not run under `lock` (a held read answered runs its stream, which takes `lock`): queued here, run by `runLater`.
  let laterLock = Lock()
  var laterQueue: [() -> Void] = []
  let laterBell: Counter = try! Counter.create()
  func later(_ body: @escaping () -> Void) {
    laterLock.lock(); laterQueue.append(body); laterLock.unlock()
    try? laterBell.add(1)
  }
  func runLater() {
    var seen: Int64 = 0
    while true {
      _ = try? laterBell.wait(until: seen + 1)
      seen = laterBell.read()
      while true {
        laterLock.lock()
        let next = laterQueue.isEmpty ? nil : laterQueue.removeFirst()
        laterLock.unlock()
        guard let body = next else { break }
        body()
      }
    }
  }
  /// What serves its tree, its windows and the other protocols: `wake` tells a server it has events to send.
  let dispatcher: IPCDispatcher
  var markers: UInt64 = 0
  /// A window that stands for none: what a request on an ended window finds.
  lazy var dead: WindowState = WindowState(id: 0, io: InputOut(mapping: try! Mapping(try! Memory.create(pages: UInt64(WindowInput.memoryBytes / 4096)), length: UInt64(WindowInput.memoryBytes)), doorbell: try! Signal.create())!)
  /// Added to when there's something for the next vblank.
  let work: Counter
  /// The latch thread's vblanks, the display's where it says (D214).
  var clock = VblankClock(origin: Clock.monotonic())
  var period: Int64 { clock.period }
  /// How long before its vblank a frame is latched: composing and copying
  /// out take about 3 ms on the CPU (todhchai's M5l).
  let latchLead: Int64 = 5_000_000
  /// The latch's lateness after its vblank, and its frame's copy done, of
  /// recent frames (ns).
  var lateness: [Int64] = []
  /// Latches begun after their vblank (plugin.replace's frames missed).
  var missedFrames = 0
  /// Keys pressed until their window's next present (ns) and until it was
  /// shown (latches), the last and the most, and how many were timed.
  var keyDraw: (last: Int64, most: Int64, frames: Int, mostFrames: Int, timed: Int) = (0, 0, 0, 0, 0)
  /// The last window shown for the first time: its title, and when.
  var firstShown: (title: String, at: Int64)?
  /// The desktop's window and a panel shown: once both have been, the
  /// desktop is up (boot.desktop, said once).
  var deskShown = false, panelShown = false, desktopUp = false
  var shownAfter: [Int64] = []
  var latches = 0
  /// Mailbox windows' presents replaced, never shown (D184).
  var replacedPresents = 0
  /// Input read, and events the windows' rings had no room for.
  var keys = 0
  /// `status`'s line of what the windows' rings dropped (events past the room they had) and the `lost` markers
  /// that told them so.
  var inputLosses: String {
    var dropped = 0, lost = 0
    for ws in windows {
      dropped += ws.io.ring.dropped
      lost += ws.io.ring.lost
    }
    return "input dropped \(dropped) lost \(lost)\n"
  }
  /// A prompt or the lock had the input at the last event (windows are told once, when it comes).
  var inputTaken = false
  /// The keyboard's repeat and layout (Desk.swift), once it is made.
  var kit: KeyboardKit? = nil
  var pointer = 0
  /// The button presses and releases routed (in `pointer` too): a test waits for a click's release by it.
  var buttons = 0
  /// The `windows` service's subscribers (a server each), the list they
  /// were last told of, and its generation.
  var subscribers: [(key: UInt64, server: UInt64, sent: UInt64, asked: Bool)] = []
  var nextSubscriber: UInt64 = 0
  var listed: [RadharcIPC.WindowInfo] = []
  var listedHidden: [UInt32] = []
  var listedSpaces: [RadharcIPC.WorkspaceInfo] = []
  var listGeneration: UInt64 = 0
  /// The questions asked on `prompt` and not yet answered, and how many
  /// have been.
  var asks: [PromptAsk] = []
  var choosers: [ChooserAsk] = []
  let chooserLock = Lock()
  var chooser: RadharcIPC.ChooserClient?
  /// Under chooserLock: the chooser is out for a call. A call waits for its
  /// provider's main thread, a one-way one until that thread takes it, and
  /// that thread may be waiting on ours: none is made under another lock or
  /// on the dispatcher's thread.
  var chooserOut = false
  /// What the chooser is to be told, in order, and whether a thread is
  /// telling it (`tellChooser`).
  var chooserJobs: [ChooserJob] = []
  var chooserTold = false
  /// One call at a time; taken under no other lock.
  let confirmLock = Lock()
  var asked = 0
  /// The frames `capture` has handed over.
  var captured = 0
  /// The clipboard, and the reads it refused.
  var clip = Clipboard()
  var clipRefused = 0
  /// The `clipboard` service's entries (D117), and its readers' streams,
  /// told of each.
  var clipFeed = ClipFeed()
  var clipReaders: [(NodeTree, TreeNode)] = []
  /// The lock screen (D118): the `lock` channels open (a ready one can
  /// unlock), and the files to tell of a change; locks, unlocks and
  /// Control-Alt-Deletes; no input for `lockAfter` (ns, 0 never) locks.
  var lockChannels: [LockChannel] = []
  var lockNodes: [(NodeTree, TreeNode)] = []
  var locks = 0, unlocks = 0, attentions = 0
  var lockAfter: Int64 = 600_000_000_000
  /// The space the mouse's absolute positions are in, where it isn't the
  /// desk's (D120: the boot framebuffer's, on a display's outputs).
  var pointerSpace: (width: Int, height: Int)?
  /// theme.switch (D119): the generation in force and the latch it came
  /// at, until every window that follows the theme shows it; the frames
  /// the last switch took, and the switches timed.
  var themeGeneration: UInt64 = 0
  var themeSince: Int?
  var themeSwitchFrames = 0
  var themeSwitches = 0
  /// The entry a drag under way carries, and the one dropped: readable by
  /// the drop's window's client until that window's next key or press.
  /// The faces in /lib/fonts, and a painter in the theme in force and the
  /// faces its typefaces name: what windows' frames are drawn with (none
  /// read: the scene's own plain frames).
  var faces: [OpenType.Font] = []
  var drawer: FrameDrawer?
  /// D114: the last input, and whether the desktop is idle (no input for
  /// `idleAfter`); the next minute's start, for the clocks, and the
  /// frames that only moved them; the pacing's p99 lateness shown (us).
  /// Each client tree's `idle` and `pacing`, told when they change.
  var lastInput: Int64 = 0
  /// The last time a window was animating: one that latched `animatedRate` presents within a second (a program drawing
  /// motion, not a panel's gauge or a status line changing now and then). The desktop is idle once neither input nor
  /// animation has been seen for `idleAfter`, so the widgets that follow `idle` keep sampling while the screen moves.
  var lastAnimated: Int64 = 0
  static let animatedRate = 5
  var idle = false
  let idleAfter: Int64 = 10_000_000_000
  var nextMinute: Int64?
  /// The meters' next reading (D211), while a window shows one.
  var nextMeter: Int64?
  var clockFrames = 0
  var pacingShown: Int64 = 0
  var watchers: [(tree: NodeTree, idle: TreeNode, pacing: TreeNode, capturing: TreeNode)] = []
  var dragEntry: ClipEntry?
  var dropped: (window: UInt32, entry: ClipEntry)?
  var drags = 0, drops = 0
  /// D116: the workspaces' work off the lock (layouts, Settings), the
  /// chords held, and the gated services' questions (Desk.swift).
  let desk = Desk()

  init(width: Int, height: Int, framebuffer: FramebufferOut, dispatcher: IPCDispatcher, work: consuming Counter) {
    self.work = work
    scene = Scene(width: width, height: height)
    unsafe Scene.glyphRows = { c in
      let font = Font.spleen8x16
      var rows = InlineArray<16, UInt8>(repeating: 0)
      guard let g = font.glyph(c) else { return rows }
      for y in 0..<16 { rows[y] = UInt8(truncatingIfNeeded: font.row(g, y) >> 24) }
      return rows
    }
    shadowAddress = UInt(bitPattern: UnsafeMutablePointer<UInt32>.allocate(capacity: width * height))
    self.framebuffer = framebuffer
    self.dispatcher = dispatcher
  }

  // MARK: UI scale (D203)

  /// `status`'s lines for the scale: each output, `scale <id> <w>x<h>+<x> <percent>%` and how it was set (`auto`,
  /// `set`), and the setting for every output (under the lock).
  func scaleStatus() -> String {
    var out = "scale \(scaleEverywhere == 0 ? "auto" : "\(scaleEverywhere)%")\n"
    for (o, s) in zip(scene.outputs, outputList()) {
      let how = ownScale(s.id) > 0 || scaleEverywhere > 0 ? "set" : "auto"
      out += "output \(s.id) \(o.area.width)x\(o.area.height)+\(o.area.x) \(UIScale.word(o.scale)) \(how)\n"
    }
    return out
  }

  /// What sets an output's scale, in whole percents (0: not set): the one for every output (Settings'
  /// `Appearance:Scale`, `ctl`'s `scale PERCENT`), and one output's own (`Outputs:<id>:Scale`, `ctl`'s `scale ID PERCENT`).
  /// An output with neither is at the scale its size and density give (`UIScale.automatic`).
  var scaleEverywhere = 0
  /// (An array of pairs: tier 0 has no hashed collections.)
  var scaleOf: [(id: UInt32, percent: Int)] = []
  func ownScale(_ id: UInt32) -> Int { scaleOf.first { $0.id == id }?.percent ?? 0 }

  /// The desk's outputs, each with its scale: the display driver's, left to right, or the boot framebuffer's one.
  func outputList() -> [(id: UInt32, area: Radharc.Rect, millimetres: Int)] {
    return [(0, Radharc.Rect(x: 0, y: 0, width: scene.width, height: scene.height), 0)]
  }

  /// An output's scale, in 120ths: its own setting, else the one for every output, else the automatic one.
  func scale(of o: (id: UInt32, area: Radharc.Rect, millimetres: Int)) -> Int {
    let own = ownScale(o.id)
    if own > 0 { return UIScale.scale(percent: own) }
    if scaleEverywhere > 0 { return UIScale.scale(percent: scaleEverywhere) }
    return UIScale.automatic(width: o.area.width, height: o.area.height, millimetres: o.millimetres)
  }

  /// The scene's outputs from the display's and the scales now (under the lock): windows at another scale are
  /// configured again, and their frames drawn again.
  func refreshOutputs() {
    apply(scene.setOutputs(outputList().map { SceneOutput(area: $0.area, scale: scale(of: $0)) }))
    noteChanges()
    wake()
  }

  /// Sets the scale for every output (0: automatic), or one output's (under the lock); whether `id` is an output.
  func setScale(percent: Int, output id: UInt32? = nil) -> Bool {
    if let id {
      guard outputList().contains(where: { $0.id == id }) else { return false }
      scaleOf.removeAll { $0.id == id }
      if percent > 0 { scaleOf.append((id, percent)) }
    } else {
      scaleEverywhere = percent
    }
    refreshOutputs()
    return true
  }

  /// The desk `width` by `height` (D147, under the lock): a new shadow,
  /// the scene resized and its effects applied, the GPU's target made
  /// again at the size, and everything composed at the next latch.
  func resizeDesk(width: Int, height: Int) {
    guard width > 0, height > 0, width != scene.width || height != scene.height else { return }
    let old = shadowAddress
    shadowAddress = UInt(bitPattern: UnsafeMutablePointer<UInt32>.allocate(capacity: width * height))
    unsafe UnsafeMutablePointer<UInt32>(bitPattern: old)!.deallocate()
    apply(scene.resize(width: width, height: height))
    refreshOutputs()
    noteChanges()
    wake()
  }

  /// The display's outputs were replaced by new images (`DisplaySink.reattach`), `width` by `height` the desk they make
  /// (under the lock). A desk of another size is resized; one of the same size (another output of its size, or the
  /// outputs in another order) still has the scene's outputs and scales set again, the GPU's targets attached to the new
  /// images, and everything drawn again.
  func outputsReplaced(width: Int, height: Int) {
    guard width > 0, height > 0 else { return }
    if width != scene.width || height != scene.height {
      resizeDesk(width: width, height: height)
      return
    }
    refreshOutputs()
    scene.damageAll()
    noteChanges()
    wake()
  }

  // MARK: The lock screen (D118)

  var canUnlock: Bool { lockChannels.contains { $0.ready } }

  /// Locks, if something can unlock; whether the screen is locked.
  func lockScreen(now: Int64) -> Bool {
    guard !scene.locked else { return true }
    guard canUnlock else { return false }
    scene.setLocked(true, now: now)
    locks += 1
    desk.ask(.store(area: "Lock", name: "Lock:Locked", value: .bool(true)))
    for (t, n) in lockNodes { later { t.ready(n) } }
    noteChanges()
    wake()
    return true
  }

  func unlockScreen(now: Int64) {
    guard scene.locked else { return }
    scene.setLocked(false, now: now)
    unlocks += 1
    desk.ask(.store(area: "Lock", name: "Lock:Locked", value: .bool(false)))
    for (t, n) in lockNodes { later { t.ready(n) } }
    noteChanges()
    wake()
  }

  /// Puts the vblanks on the latch of the frame just shown, if the
  /// display said when it was.
  func followDisplay() {}

  func windowList() -> [RadharcIPC.WindowInfo] {
    scene.windows.filter { !$0.isView && $0.popupOf == nil }.map {
      RadharcIPC.WindowInfo(id: $0.id, area: RadharcIPC.Area(x: Int32($0.content.x), y: Int32($0.content.y),
                                                             width: Int32($0.content.width),
                                                             height: Int32($0.content.height)),
                            focused: $0.id == scene.focused, title: $0.title)
    }
  }

  /// After anything that may change the list: the subscribers that asked (`watch`) hear if it did.
  func noteChanges() {
    // Another workspace shown: its theme (D119).
    if scene.current != desk.themedSpace {
      desk.themedSpace = scene.current
      desk.ask(.theme)
    }
    let now = windowList()
    // Hiding and showing are changes too (M6l: Deskbar marks hidden ones).
    let hiddenNow = scene.windows.filter { $0.hidden }.map { $0.id }
    // So are the workspaces (D116: Deskbar shows them).
    let spacesNow = scene.workspaceInfos()
    guard now != listed || hiddenNow != listedHidden || spacesNow != listedSpaces else { return }
    listed = now
    listedHidden = hiddenNow
    listedSpaces = spacesNow
    listGeneration += 1
    for s in subscribers where s.asked && s.server != 0 { dispatcher.wake(s.server) }
  }

  func window(_ id: UInt32) -> WindowState? { windows.first { $0.id == id } }

  /// Something for the next vblank.
  func wake() { try? work.add(1) }

  /// The vblank's work: each window's oldest drawn present (a hidden
  /// window's at most once a second), composed with the rest of the
  /// damage, copied out, and the windows told. Under the lock.
  func latch(vblank: Int64, now: Int64) {
    var latched: [(WindowState, Int64)] = []
    for ws in windows {
      guard !ws.presents.queue.isEmpty else { continue }
      if scene.isHidden(ws.id) && vblank - ws.lastLatched < 1_000_000_000 - period / 2 { continue }
      // FIFO's oldest present once drawn, mailbox's newest drawn; what the last one read and nothing reads now is free.
      var releases: [ImageRelease] = []
      let before = ws.presents.replaced
      guard let q = ws.presents.latch(drawn: { isDrawn($0, ws) }, releases: &releases) else { continue }
      apply(releases, ws)
      replacedPresents += ws.presents.replaced - before
      scene.present(ws.id, seq: q.seq, size: q.size, layers: q.layers, damage: q.damage)
      ws.lastLatched = vblank
      noteAnimation(ws, now: now)
      if q.theme != 0 { ws.shownTheme = q.theme }
      latched.append((ws, q.number))
    }
    render()
    let done = Clock.monotonic()
    latches += 1
    desk.latched(latches)
    noteThemeSwitch()
    record(&lateness, now - (vblank - latchLead))
    // A latch begun after its vblank: that frame missed it.
    if now > vblank { missedFrames += 1 }
    record(&shownAfter, done - vblank)
    notePacing()
    for (ws, _) in latched {
      if !ws.everShown {
        ws.everShown = true
        firstShown = (scene.window(ws.id)?.title ?? "", done)
      }
      if !desktopUp, let w = scene.window(ws.id) {
        deskShown = deskShown || w.desktop
        panelShown = panelShown || w.panel
      }
      if let k = ws.keyAt, let drawn = ws.keyDrawn {
        let frames = latches - k.latch
        keyDraw = (drawn, max(keyDraw.most, drawn), frames, max(keyDraw.mostFrames, frames), keyDraw.timed + 1)
        ws.keyAt = nil
        ws.keyDrawn = nil
      }
    }
    if deskShown, panelShown, !desktopUp {
      // Monotonic time is from kernel entry: the boot to the desktop.
      desktopUp = true
      print("radharc: desktop up at \(done / 1_000_000) ms")
      print("  budget name=boot.desktop value=\(done) unit=ns limit=3000000000")
    }
    for (ws, number) in latched {
      ws.frames.append(RadharcIPC.Frame(presented: number, presentedAt: max(done, vblank), vblank: vblank,
                                        target: vblank + period,
                                        credits: UInt32(ws.presents.credits)))
      if ws.server != 0 { dispatcher.wake(ws.server) }
    }
  }

  /// Whether every image a present reads is drawn: its acquire counter at the present's value.
  func isDrawn(_ q: QueuedPresent, _ ws: WindowState) -> Bool {
    ws.images.allSatisfy { i in !q.used.contains(i.id) || i.fence.read(0) >= q.acquire }
  }

  /// Raises the release counters of a window's images that nothing reads now.
  func apply(_ releases: [ImageRelease], _ ws: WindowState) {
    for r in releases {
      for i in ws.images where i.id == r.image { release(i, to: r.value) }
    }
  }


  /// Raises an image's release counter to `value` (counters only add, D25).
  func release(_ i: ImageState, to value: Int64) {
    let now = i.fence.read(1)
    if value > now { try? i.fence.add(value - now, index: 1) }
  }

  /// Whether the next vblank has work: damage, or a present to take now.
  /// The time a throttled present comes due, if that's all there is.
  func due(at vblank: Int64) -> Int64? {
    if !scene.damage.isEmpty { return 0 }
    // The timers (D114): idle, and the clocks' next minute, which `tick`
    // turns into damage when it comes.
    var next: Int64? = idle ? nextMinute : min(max(lastInput, lastAnimated) + idleAfter, nextMinute ?? .max)
    // The lock's (D118).
    if lockAfter > 0, !scene.locked, canUnlock { next = min(next ?? .max, lastInput + lockAfter) }
    // The frame-rate meters' (D211).
    if let m = nextMeter { next = min(next ?? m, m) }
    for ws in windows where !ws.presents.queue.isEmpty {
      guard scene.isHidden(ws.id) else { return 0 }
      let at = ws.lastLatched + 1_000_000_000 - period / 2
      if at <= vblank { return 0 }
      next = min(next ?? at, at)
    }
    return next
  }

  func record(_ samples: inout [Int64], _ v: Int64) {
    if samples.count == 120 { samples.removeFirst() }
    samples.append(v)
  }





  /// Whether a trusted surface is up: the prompt, or the lock screen (D111, D118). A frame of the screen is never
  /// served then, nor of an image drawn then (D210).
  var trusted: Bool { scene.trusted }

  /// Whether the last desk composed had a trusted surface in it: its pixels stay in the shadow (and on the GPU's shown
  /// target) until the next compose, so neither is read out meanwhile (`capture` on the boot framebuffer, `pixel`).
  var shadowSecurity = ShadowSecurity()

  /// Composes the damage into the shadow, and copies it to the framebuffer.
  func render() {
    // A window moved to another output is at its scale (D203), and told.
    apply(scene.settleScales())
    refreshFrames()
    refreshClocks()
    var d = scene.takeDamage()
    guard !d.isEmpty else { return }
    shadowSecurity.composed(trusted: trusted, locked: scene.locked, panel: scene.promptLayout?.panel)
    var drawn = false
    if !drawn {
      let font = Font.spleen8x16
      unsafe scene.compose(d, into: shadow, stride: scene.width) { c in
        var rows = InlineArray<16, UInt8>(repeating: 0)
        guard let g = font.glyph(c) else { return rows }
        for y in 0..<16 { rows[y] = UInt8(truncatingIfNeeded: font.row(g, y) >> 24) }
        return rows
      }
    }
    unsafe framebuffer.copy(d, from: shadow, width: scene.width, secure: trusted)
    frames += 1
    if damaged.count == damageKept { damaged.removeFirst() }
    damaged.append((frames, d))
  }

  /// Acts on what the scene asked: configures and focus, as events.
  func apply(_ effects: [SceneEffect]) {
    for e in effects {
      switch e {
      case .configure(let id, let w, let h, let seq, let focused):
        guard let ws = window(id) else { continue }
        ws.last = RadharcIPC.Configure(seq: seq, width: UInt32(w), height: UInt32(h), focused: focused)
        // The size in logical pixels, for a client that asked (D203): the scale of the output it is on.
        let sw = scene.window(id)
        let scale = sw?.scale ?? UIScale.one
        // What a client asked for is told back exactly (`logical`); a size that comes from the screen (the desktop, a
        // fullscreen or a tiled window) is the fewest logical pixels that reach its pixels.
        let exact = sw.map { !($0.desktop || $0.fullscreen || $0.tiled) } ?? true
        ws.lastScaling = RadharcIPC.Scaling(
          seq: seq, width: UInt32(exact ? UIScale.logical(w, scale) : UIScale.logicalCovering(w, scale)),
          height: UInt32(exact ? UIScale.logical(h, scale) : UIScale.logicalCovering(h, scale)), scale: UInt32(scale))
        ws.scalings.append(ws.lastScaling)
        queue(ws, ws.last)
      case .focus(let id):
        for ws in windows where ws.last.seq != 0 && ws.last.focused != (ws.id == id) {
          ws.last.focused = ws.id == id
          queue(ws, ws.last)
        }
      case .moved(let id, let x, let y):
        guard let ws = window(id) else { continue }
        ws.moves.append((Int32(x), Int32(y)))
        if ws.server != 0 { dispatcher.wake(ws.server) }
      case .viewGone(let id, let embedding):
        guard let ws = window(id) else { continue }
        ws.viewsGone.append(embedding)
        if ws.server != 0 { dispatcher.wake(ws.server) }
      case .closeRequested(let id):
        guard let ws = window(id) else { continue }
        ws.closeAsked = true
        if ws.server != 0 { dispatcher.wake(ws.server) }
      case .dragOver(let id, let types, let x, let y): tell(id, .over(types, Int32(x), Int32(y)))
      case .dragLeft(let id): tell(id, .left)
      case .drop(let id, let types, let x, let y):
        if let e = dragEntry { dropped = (id, e) }
        dragEntry = nil
        drops += 1
        tell(id, .drop(types, Int32(x), Int32(y)))
      case .dragEnded(let id, let dropped):
        if !dropped { dragEntry = nil }
        tell(id, .ended(dropped))
      case .arrange(let n):
        desk.ask(.arrange(n))
      }
    }
  }

  /// The theme in force: the scene's colours, and a painter for the frames,
  /// each of which is drawn again (under the lock).
  /// A theme's switch is done once every visible window that follows the
  /// theme shows a present drawn in it (D119).
  func noteThemeSwitch() {
    guard let since = themeSince else { return }
    for ws in windows where ws.drawingTheme != 0 && !scene.isHidden(ws.id) && ws.shownTheme < themeGeneration {
      return
    }
    themeSwitchFrames = latches - since
    themeSwitches += 1
    themeSince = nil
  }

  func setTheme(_ theme: Theme, generation: UInt64) {
    themeGeneration = generation
    themeSince = latches
    scene.decorations = Decorations(theme)
    guard !faces.isEmpty else { return }
    if drawer == nil { drawer = FrameDrawer(self) }
    drawer?.use(Painter(theme: theme, fonts: Fonts(theme: theme, from: faces),
                        cache: GlyphCache(coverageSize: 512, fieldSize: 64)))
    for w in scene.windows { scene.setChrome(w.id, nil) }
    for ws in windows {
      ws.templates = []
      ws.asked = []
      ws.clockFaces = []
      ws.clockAsked = []
    }
    for w in scene.windows where w.clock != nil { scene.setClockFace(w.id, nil) }
  }

  /// Each decorated window's frame drawn again if its title, focus or size
  /// changed since it was (under the lock, before the damage is taken).
  /// Its frame drawn by the drawer, on its thread, for its title and
  /// focus once, and made at its size from that here; until it is drawn,
  /// the window keeps the frame it had (or the scene's own, a new one's).
  func refreshFrames() {
    guard let drawer else { return }
    for w in scene.windows where !w.undecorated && !w.isView {
      let focused = w.id == scene.focused
      let zoomable = w.zoomable
      if let c = w.chrome, c.fits(title: w.title, focused: focused, zoomable: zoomable, scale: w.scale,
                                  contentWidth: w.content.width, contentHeight: w.content.height) { continue }
      guard let ws = window(w.id) else { continue }
      let scale = w.scale
      func same(_ t: String) -> Bool { t.utf8.elementsEqual(w.title.utf8) }
      guard let t = ws.templates.first(where: {
        $0.focused == focused && $0.zoomable == zoomable && $0.scale == scale && same($0.title)
      }) else {
        if !ws.asked.contains(where: { $0.focused == focused && $0.zoomable == zoomable && $0.scale == scale && same($0.title) }) {
          ws.asked.append((w.title, focused, zoomable, scale))
          drawer.ask(window: w.id, title: w.title, focused: focused, zoomable: zoomable, scale: scale)
        }
        continue
      }
      scene.setChrome(w.id, WindowChrome(t, contentWidth: w.content.width, contentHeight: w.content.height))
    }
  }

  /// A template drawn: the window's, if it is still there and the theme
  /// the same (under the lock).
  func drawn(_ t: FrameTemplate, window id: UInt32) {
    guard let ws = window(id) else { return }
    ws.asked.removeAll {
      $0.focused == t.focused && $0.zoomable == t.zoomable && $0.scale == t.scale && $0.title.utf8.elementsEqual(t.title.utf8)
    }
    ws.templates = ws.templates.filter { $0.focused != t.focused || $0.zoomable != t.zoomable } + [t]
    scene.damageAll()  // the frame is drawn at the next latch
    wake()
  }

  /// Each clock's face for the time it shows, if drawn; else asked of the
  /// drawer, with the next minute's, drawn ahead (under the lock).
  func refreshClocks() {
    guard let drawer else { return }
    for w in scene.windows {
      guard let c = w.clock, let ws = window(w.id) else { continue }
      let now = scene.clockString(w)
      let next = ClockText.text(minuteOfDay: (scene.clockText.minuteOfDay + 1) % (24 * 60), hours24: c.hours24)
      let (width, height, scale) = (c.area.width, c.area.height, w.scale)
      if !(w.clockFace?.fits(text: now, width: width, height: height, scale: scale) ?? false),
        let f = ws.clockFaces.first(where: { $0.fits(text: now, width: width, height: height, scale: scale) })
      {
        scene.setClockFace(w.id, f)
      }
      ws.clockFaces.removeAll {
        !$0.fits(text: now, width: width, height: height, scale: scale) && !$0.fits(text: next, width: width, height: height, scale: scale)
      }
      for text in [now, next] where !ws.clockFaces.contains(where: { $0.fits(text: text, width: width, height: height, scale: scale) })
        && !ws.clockAsked.contains(where: { $0.scale == scale && $0.text.utf8.elementsEqual(text.utf8) })
      {
        ws.clockAsked.append((text, scale))
        drawer.ask(clock: w.id, text: text, width: width, height: height, scale: scale)
      }
    }
  }

  /// A clock's face drawn: the window's, if it is still there and the theme
  /// the same (under the lock).
  func drawn(_ f: ClockFace, window id: UInt32) {
    guard let ws = window(id) else { return }
    ws.clockAsked.removeAll { $0.scale == f.scale && $0.text.utf8.elementsEqual(f.text.utf8) }
    ws.clockFaces.append(f)
    refreshClocks()
    wake()
  }

  /// The timers on the latch thread's one wait (D114), at `now`: the
  /// desktop idle once `idleAfter` passes without input; the clocks' time
  /// at each minute, and when the next starts.
  func tick(_ now: Int64) {
    tickMeters(now)
    clip.expire(now: now)
    if !idle && now - max(lastInput, lastAnimated) >= idleAfter {
      idle = true
      for w in watchers { later { w.tree.ready(w.idle) } }
    }
    if lockAfter > 0, !scene.locked, now - lastInput >= lockAfter { _ = lockScreen(now: now) }
    guard scene.windows.contains(where: { $0.clock != nil }) else {
      nextMinute = nil
      return
    }
    let real = Clock.realtime()
    let minute = ClockText.minuteOfDay(real)
    if !scene.clockText.set || scene.clockText.minuteOfDay != minute {
      if scene.clockText.set { clockFrames += 1 }
      scene.clockText = (minute, true)
      refreshClocks()
    }
    nextMinute = now + (60_000_000_000 - real % 60_000_000_000)
  }

  /// Each meter's reading once a second (D211): the window's presents taken and latched since the last, as rates.
  func tickMeters(_ now: Int64) {
    guard let due = nextMeter, now >= due else { return }
    var next: Int64?
    for ws in windows where ws.meterOn {
      let last = ws.meterLast
      if now - last.at >= 1_000_000_000 {
        let drawn = Meter.rate(ws.presents.taken - last.taken, over: now - last.at)
        let shown = Meter.rate(ws.presents.latched - last.latched, over: now - last.at)
        ws.meterLast = (ws.presents.taken, ws.presents.latched, now)
        scene.setMeter(ws.id, Meter.lines(drawn: drawn, shown: shown))
      }
      next = min(next ?? ws.meterLast.at + 1_000_000_000, ws.meterLast.at + 1_000_000_000)
    }
    nextMeter = next
  }

  /// Window `ws` shows a meter, or stops (D211).
  func setMeter(_ ws: WindowState, on: Bool, now: Int64) {
    ws.meterOn = on
    if on {
      ws.meterLast = (ws.presents.taken, ws.presents.latched, now)
      scene.setMeter(ws.id, Meter.lines(drawn: nil, shown: nil))
      nextMeter = min(nextMeter ?? now + 1_000_000_000, now + 1_000_000_000)
    } else {
      scene.setMeter(ws.id, [])
      if !windows.contains(where: { $0.meterOn }) { nextMeter = nil }
    }
    wake()
  }

  /// A present of `ws` latched at `now`: the desktop is active again if the window has latched `animatedRate` within a
  /// second, which is animation.
  func noteAnimation(_ ws: WindowState, now: Int64) {
    if now - ws.rateStart >= 1_000_000_000 {
      ws.rateStart = now
      ws.rateCount = 0
    }
    ws.rateCount += 1
    guard ws.rateCount >= Self.animatedRate else { return }
    lastAnimated = now
    guard idle else { return }
    idle = false
    for w in watchers { later { w.tree.ready(w.idle) } }
  }

  /// Input came (before it is routed): the desktop is active again.
  func input(_ now: Int64) {
    lastInput = now
    guard idle else { return }
    idle = false
    for w in watchers { later { w.tree.ready(w.idle) } }
    wake()  // the idle deadline is armed again
  }

  /// A `capture` channel came or went: whoever reads `capturing` is told.
  func noteCapturing() {
    for w in watchers { later { w.tree.ready(w.capturing) } }
  }

  /// After a latch: the pacing's p99 lateness, told when it moves 100 us.
  func notePacing() {
    let p = pacingP99
    guard p > pacingShown ? p - pacingShown >= 100 : pacingShown - p >= 100 else { return }
    pacingShown = p
    for w in watchers { later { w.tree.ready(w.pacing) } }
  }

  /// The 99th percentile of the recent latches' lateness, in microseconds.
  var pacingP99: Int64 {
    guard !lateness.isEmpty else { return 0 }
    let sorted = lateness.sorted()
    return max(0, sorted[min(sorted.count - 1, sorted.count * 99 / 100)] / 1000)
  }

  /// A drag's event for window `id`.
  func tell(_ id: UInt32, _ e: DragEvent) {
    guard let ws = window(id) else { return }
    ws.drags.append(e)
    if ws.server != 0 { dispatcher.wake(ws.server) }
  }

  /// A key or a press reached window `id`: what was dropped on it can't
  /// be read any more.
  func inputReached(_ id: UInt32) {
    if dropped?.window == id { dropped = nil }
  }

  func queue(_ ws: WindowState, _ c: RadharcIPC.Configure) {
    ws.pending.append(c)
    if ws.server != 0 { dispatcher.wake(ws.server) }
  }

  /// What the prompt's input came to: an answer goes to the open that
  /// asked, whose read waits for it, or confirms/cancels a file chooser.
  /// Under the lock.
  func prompted(_ o: Prompts.Outcome) {
    guard case .answered(let id, let reply) = o else { return }
    if desk.answered(id, reply) { return }
    if let i = asks.firstIndex(where: { $0.id == id }) {
      let ask = asks.remove(at: i)
      ask.reply = reply
      if let node = ask.node { later { ask.tree.ready(node) } }
      return
    }
    guard let i = choosers.firstIndex(where: { $0.id == id }) else { return }
    let c = choosers[i]
    if reply.starts(with: "once".utf8) {
      guard !c.confirming else { return }
      c.confirming = true
      _ = try? Thread.spawn { [self] in
        confirmChooser(c)
      }.release()
    } else {
      choosers.remove(at: i)
      finishChooser(c, file: nil)
    }
  }

  func confirmChooser(_ c: ChooserAsk) {
    let answer = confirmLock.withLock { () -> Result<UInt64, IPCError<RadharcIPC.WindowError>> in
      // (lock and unlock: withLock returns only a copyable value.)
      chooserLock.lock()
      var client = chooser.take()
      chooserOut = client != nil
      chooserLock.unlock()
      guard client != nil else { return .failure(.remote(.unavailable)) }
      let result: Result<UInt64, IPCError<RadharcIPC.WindowError>>
      do throws(IPCError<RadharcIPC.WindowError>) {
        result = .success(try client!.confirm(id: c.id).release())
      } catch {
        result = .failure(error)
      }
      chooserLock.lock()
      chooserOut = false
      // Back, unless another registered meanwhile.
      if chooser == nil { chooser = client.take() }
      chooserLock.unlock()
      return result
    }
    do throws(IPCError<RadharcIPC.WindowError>) {
      let raw = try answer.get()
      lock.withLock {
        c.confirming = false
        guard let i = choosers.firstIndex(where: { $0 === c }) else {
          _ = Handle(raw: raw)
          return
        }
        choosers.remove(at: i)
        scene.withdraw(c.id, now: Clock.monotonic())
        finishChooser(c, file: raw)
      }
    } catch {
      if case .remote(.invalid) = error {
        lock.withLock {
          c.confirming = false
          wake()
        }
        return
      }
      lock.withLock {
        c.confirming = false
        guard let i = choosers.firstIndex(where: { $0 === c }) else { return }
        choosers.remove(at: i)
        scene.withdraw(c.id, now: Clock.monotonic())
        finishChooser(c, file: nil)
      }
    }
  }

  /// Tells the chooser `job` on a thread of its own, after what it was told before.
  func tellChooser(_ job: ChooserJob) {
    let start = chooserLock.withLock { () -> Bool in
      chooserJobs.append(job)
      defer { chooserTold = true }
      return !chooserTold
    }
    guard start else { return }
    do throws(Status) {
      _ = try Thread.spawn { [self] in tellChooser() }.release()
    } catch {
      chooserLock.withLock { chooserTold = false }
    }
  }

  func tellChooser() {
    while let job = chooserLock.withLock({ () -> ChooserJob? in
      if chooserJobs.isEmpty {
        chooserTold = false
        return nil
      }
      return chooserJobs.removeFirst()
    }) {
      let told = confirmLock.withLock { () -> Bool in
        chooserLock.lock()
        var client = chooser.take()
        chooserOut = client != nil
        chooserLock.unlock()
        guard client != nil else { return false }
        var ok = true
        do throws(IPCError<Never>) {
          if let view = job.view.take() {
            try client!.begin(id: job.id, view: view, mode: job.mode, types: job.types, name: job.name, app: job.app)
          } else {
            try client!.cancel(id: job.id)
          }
        } catch { ok = false }
        chooserLock.lock()
        chooserOut = false
        if chooser == nil { chooser = client.take() }
        chooserLock.unlock()
        return ok
      }
      guard !told, job.begins else { continue }
      // It never heard the question: nothing is chosen.
      lock.withLock {
        guard let i = choosers.firstIndex(where: { $0.id == job.id }) else { return }
        let c = choosers.remove(at: i)
        scene.withdraw(c.id, now: Clock.monotonic())
        finishChooser(c, file: nil)
      }
    }
  }

  func finishChooser(_ c: ChooserAsk, file: UInt64?) {
    if file == nil { tellChooser(ChooserJob(id: c.id)) }
    apply(scene.close(c.view))
    if let ws = window(c.window) {
      if let raw = file {
        if ws.chosenFile != 0 { _ = Handle(raw: ws.chosenFile) }
        ws.chosenFile = raw
        ws.chosen.append(true)
      } else {
        ws.chosen.append(false)
      }
      if ws.server != 0 { dispatcher.wake(ws.server) }
    } else if let raw = file {
      _ = Handle(raw: raw)
    }
    wake()
  }
}

