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
import Loinnir
import Node
import OpenType
import Radharc
import Settings
import Sys
import Themes
import UICore

/// An image a client shares: its pixels mapped, its VMO (kept for a renderer that imports it, `GPUDevice.importHandle`: the
/// GPU renderer samples a client's GPU image in place where its device can, and uploads the mapped pixels where it can't), and
/// its fence.
final class ImageState: @unchecked Sendable {
  /// The images added so far (`Pixels.source`), counted under the state's lock.
  nonisolated(unsafe) static var sources: UInt64 = 0
  let id: UInt32
  /// What it costs its client's budget (`ImageBudget`).
  let bytes: Int
  let vmo: Handle
  let mapping: Mapping
  /// Word 0 the acquire counter (the client advances it), word 1 the release counter (Radharc does).
  let fence: Counter
  init(id: UInt32, bytes: Int, vmo: consuming Handle, mapping: consuming Mapping, fence: consuming Counter) {
    self.id = id
    self.bytes = bytes
    self.vmo = vmo
    self.mapping = mapping
    self.fence = fence
  }
}

/// A view's token: a page that holds only the mark `WindowSession.embed` knows the view by. Radharc alone can write it, and nothing of the
/// view's input is in it.
final class ViewToken: @unchecked Sendable {
  static let bytes: UInt64 = 4096
  let memory: Handle
  let mapping: Mapping
  init() throws(Status) {
    let memory = try Memory.create(pages: 1)
    mapping = try Mapping(memory, length: Self.bytes)
    self.memory = memory
  }
}

/// A window's input ring, mapped, and the doorbell to its client.
final class InputOut: @unchecked Sendable {
  let mapping: Mapping
  var ring: InputProducer
  let doorbell: Handle
  /// The doorbell's word, in the input Memory after the ring.
  let word: UInt64
  init?(mapping: consuming Mapping, doorbell: consuming Handle) {
    guard unsafe WindowInput.create(mapping.address), let ring = unsafe InputProducer(attaching: mapping.address) else {
      return nil
    }
    word = mapping.base + UInt64(WindowInput.doorbellOffset)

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

/// The output on the boot framebuffer.
@safe final class FramebufferOut: @unchecked Sendable {
  let address: UInt
  let stride: Int
  let swap: Bool  // the framebuffer's pixels are 0x00BBGGRR
  /// A display driver's outputs (D120), in its place, if there is one.
  let display: DisplaySink?
  init(_ address: UnsafeMutableRawPointer, stride: Int, swap: Bool, display: DisplaySink? = nil) {
    self.address = UInt(bitPattern: address)
    self.stride = stride
    self.swap = swap
    self.display = display
  }

  /// The pixel at (x, y) of the desk as the output last shown holds it, as 0x00RRGGBB: read back from the memory the
  /// copies went to (the boot framebuffer, or the display driver's shown image), nil where nothing was shown yet.
  func shown(x: Int, y: Int) -> UInt32? {
    if let display { return display.shown(x: x, y: y) }
    let p = mmioRead32(UInt64(address) + UInt64((y * stride + x) * 4))
    return swap ? (p >> 16 & 0xFF) | (p & 0xFF00) | (p & 0xFF) << 16 : p
  }

  func copy(_ d: Radharc.Rect, from shadow: UnsafeMutablePointer<UInt32>, width: Int, secure: Bool) {
    if let display {
      unsafe display.copy(d, from: shadow, width: width, secure: secure)
      return
    }
    for y in d.y..<d.maxY {
      // A window of a lease is no memory of ours: one aligned word at a time.
      let dst = UInt64(address) + UInt64((y * stride + d.x) * 4)
      let src = unsafe shadow + y * width + d.x
      for x in 0..<d.width {
        let p = unsafe src[x]
        mmioWrite32(dst + UInt64(x * 4), swap ? (p >> 16 & 0xFF) | (p & 0xFF00) | (p & 0xFF) << 16 : p)
      }
    }
    ath_combined_flush()  // the last rows too are on the screen now, not at some later store
  }
}

/// A window's server-side state.
final class WindowState: @unchecked Sendable {
  /// How far behind its client is reading (D213).
  var flow = EventFlow()
  let id: UInt32
  var images: [ImageState] = []
  let io: InputOut
  /// Where its menu bar goes now, to tell it.
  var barPlace: RadharcIPC.MenuBarPlace?
  /// A view's token, which goes with it.
  let token: ViewToken?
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
  init(id: UInt32, io: InputOut, token: ViewToken? = nil) {
    self.id = id
    self.io = io
    self.token = token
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
  /// What `pixel` reads: a pixel, or (`cols` not 0) an area's samples.
  var probe = (x: 0, y: 0, width: 0, height: 0, cols: 0, rows: 0)
  /// The last frames' damage, oldest first (at most `damageKept`): `pixel` says from which frame on an area is unchanged.
  var damaged: [(frame: Int, rect: Radharc.Rect)] = []

  let dispatcher: IPCDispatcher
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
  /// Where each of those frames' time went, for `status`'s slowest; and the one being made.
  var frameParts: [FrameParts] = []
  var parts = FrameParts()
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
  var pointer = 0, buttons = 0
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
  /// The screen is locked by the user, or for want of input (D118); and because an encrypted volume is, whose question
  /// is `volumeAsk` (Unlock.swift), a passphrase typed to it. The scene is locked for either.
  var screenLocked = false, volumeLocked = false
  var volumeAsk: UInt64 = 0, volumeTyped = false
  let volumeBell: Counter
  /// Raised once the settings can be read, or won't be.
  let volumeOpened: Counter
  var lockAfter: Int64 = 600_000_000_000
  /// Appearance's settings on trial (settings(2)), and when they go back.
  var trial = SettingTrial()
  /// The space the mouse's absolute positions are in, where it isn't the
  /// desk's (D120: the boot framebuffer's, on a display's outputs).
  var pointerSpace: (width: Int, height: Int)?
  /// The GPU's renderer (D121), where there is a GPU.
  var gpu: GPURenderer?
  /// The renderers opened after one failed, and whether one is to be opened at the next frame (`gpuFailed`).
  var reopen = GPUReopen()
  var reopenDue = false
  /// Whether the GPU's frames are shown as they are (its two targets attached to the display's one output): nothing on
  /// the CPU copies or reads them.
  var directOn = false
  /// The target the last latch drew for the display to show, after the lock (`showDirect`); and whether the display
  /// refused the last, so that the CPU's path draws the next whole.
  var directShow: UInt32?
  /// Frames handed over by `capture` (D210).
  var captured = 0
  var directFailed = false
  /// Where the GPU is found (Radharc's namespace), once there is a display driver to show on.
  var gpuNamespace: Namespace?
  /// A GPU that comes after Radharc does (devmgr is still binding drivers when the display is found): tried again
  /// every half second while devmgr binds, and once when it is done. nil: none is wanted (no display driver).
  var gpuLate: (ns: Namespace, tries: Int, next: Int64)?
  /// Why the last look for a GPU found none that renders.
  var gpuRefusal = "none looked for"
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
  let desk: Desk

  init(width: Int, height: Int, framebuffer: FramebufferOut, dispatcher: IPCDispatcher, work: consuming Counter, bell: consuming Counter,
       volumeBell: consuming Counter, volumeOpened: consuming Counter) {
    self.work = work
    self.volumeBell = volumeBell
    self.volumeOpened = volumeOpened
    desk = Desk(bell: bell)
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
    if let sink = framebuffer.display {
      return sink.lock.withLock {
        sink.outputs.map { (id: $0.id, area: Radharc.Rect(x: $0.x, y: 0, width: $0.width, height: $0.height), millimetres: $0.millimetres) }
      }
    }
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
    if gpu != nil { gpu = makeGPU(width: width, height: height) }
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
    if gpu != nil { gpu = makeGPU(width: width, height: height) }
    scene.damageAll()
    noteChanges()
    wake()
  }

  // MARK: The lock screen (D118)

  var canUnlock: Bool { lockChannels.contains { $0.ready } }

  /// Locks, if something can unlock; whether the screen is locked.
  func lockScreen(now: Int64) -> Bool {
    guard !scene.locked else { return screenLocked }
    guard canUnlock else { return false }
    screenLocked = true
    scene.setLocked(true, now: now)
    locks += 1
    desk.ask(.store(area: "Lock", name: "Lock:Locked", value: .bool(true)))
    for (t, n) in lockNodes { t.ready(n) }
    noteChanges()
    wake()
    return true
  }

  func unlockScreen(now: Int64) {
    guard screenLocked else { return }
    screenLocked = false
    scene.setLocked(volumeLocked, now: now)
    unlocks += 1
    desk.ask(.store(area: "Lock", name: "Lock:Locked", value: .bool(false)))
    for (t, n) in lockNodes { t.ready(n) }
    noteChanges()
    wake()
  }

  /// Puts the vblanks on the latch of the frame just shown, if the
  /// display said when it was.
  func followDisplay() {
    guard let sink = framebuffer.display else { return }
    let at = sink.takeLatched()
    lock.withLock { clock.latched(at) }
  }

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
    let entered = Clock.monotonic()
    parts = FrameParts()
    parts.lock = entered - now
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
    parts.presents = Clock.monotonic() - entered
    render()
    let done = Clock.monotonic()
    parts.whole = done - now
    if frameParts.count == 120 { frameParts.removeFirst() }
    frameParts.append(parts)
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

  /// Shows the target the latch drew, on the latch thread with the state's lock dropped. If the display refuses it,
  /// the next latch draws the whole desk on the CPU's path, as a frame that fails on the GPU is.
  func showDirect() {
    guard let i = lock.withLock({ () -> UInt32? in
      defer { directShow = nil }
      return directShow
    }), let sink = framebuffer.display
    else { return }
    if sink.presentDirect(i) { return }
    lock.withLock {
      directFailed = true
      scene.damageAll()
    }
    wake()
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
    // A setting's on trial.
    if let t = trial.deadline { next = min(next ?? t, t) }
    // The frame-rate meters' (D211).
    if let m = nextMeter { next = min(next ?? m, m) }
    // The next look for a GPU that came late (`lateGPU`), on a desk where nothing else changes.
    if gpu == nil, let late = gpuLate, late.tries < 40 {
      if late.next <= vblank { return 0 }
      next = min(next ?? late.next, late.next)
    }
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

  /// A GPU renderer for the desk: on a display that can show the GPU's own frames (one output, the desk's size, and a
  /// GPU driver that imports the display's images as targets) it draws into the output's two images, so a frame is shown
  /// with no copy; else the CPU copies its frames.
  func makeGPU(width: Int, height: Int) -> GPURenderer? {
    guard let ns = gpuNamespace else { return nil }
    let made: GPURenderer
    do throws(LoinnirError) { made = try GPURenderer.opened(ns, width: width, height: height) } catch {
      gpuRefusal = describe(error)
      return nil
    }
    directOn = false
    guard let sink = framebuffer.display, sink.canShowDirect(width: width, height: height) else { return made }
    directOn = sink.drawInto(made)
    // Where the frames could have been shown as they are, say that each is copied instead: a frame then costs the GPU's
    // copy into memory the CPU reads, and the CPU's into the output's image.
    if !directOn, made.backend.utf8.elementsEqual("mali".utf8) {
      print("radharc: the GPU can't draw into the display's images: each frame is copied to them")
    }
    return made
  }

  /// The one line that says what composes the desk.
  func sayRenderer(_ g: GPURenderer?) {
    if let g {
      print("radharc: composing on \(g.device) (\(g.backend))")
    } else {
      print("radharc: composing on the CPU: no GPU that renders (\(gpuRefusal))")
    }
  }

  /// `status`'s line while the CPU composes: with a reason in brackets once no GPU is looked for any more.
  var cpuLine: String {
    if reopen.gaveUp { return "renderer cpu (the GPU failed)\n" }
    if reopenDue { return "renderer cpu\n" }
    return gpuLate.map({ $0.tries < 40 }) ?? false ? "renderer cpu\n" : "renderer cpu (no GPU that renders: \(gpuRefusal))\n"
  }

  /// Opens the GPU renderer if a GPU has come since Radharc started (see `gpuLate`); the whole desk is composed again
  /// by it.
  func lateGPU() {
    guard gpu == nil, let late = gpuLate, late.tries < 40, Clock.monotonic() >= late.next else { return }
    let binding = devmgrBinding(late.ns)
    gpuLate = (late.ns, binding ? late.tries + 1 : 40, Clock.monotonic() + 500_000_000)
    gpu = makeGPU(width: scene.width, height: scene.height)
    if let g = gpu {
      gpuLate = nil
      sayRenderer(g)
      scene.damageAll()
    } else if gpuLate.map({ $0.tries >= 40 }) ?? false {
      sayRenderer(nil)
    }
  }

  /// A frame of the GPU's failed, or no new renderer opened. A lost context stays lost (a fault or a reset), so the
  /// renderer is dropped whole; another is opened at the next frame, a few times, and then the CPU draws.
  func gpuFailed(_ why: String) {
    gpu = nil
    gpuLate = nil
    directOn = false
    directShow = nil
    directFailed = false
    reopenDue = reopen.failed()
    if reopenDue {
      print("radharc: the GPU's frame failed (\(why)): opening a new renderer")
    } else {
      print("radharc: the GPU's frame failed (\(why)): composing on the CPU from now on")
    }
    scene.damageAll()
    wake()
  }

  /// Opens the renderer `gpuFailed` asked for; the whole desk is composed again.
  func reopenGPU() {
    guard reopenDue else { return }
    reopenDue = false
    gpu = makeGPU(width: scene.width, height: scene.height)
    if let g = gpu {
      sayRenderer(g)
      scene.damageAll()
    } else {
      gpuFailed("no renderer opened")
    }
  }

  /// Whether a trusted surface is up: the prompt, or the lock screen (D111, D118). A frame of the screen is never
  /// served then, nor of an image drawn then (D210).
  var trusted: Bool { scene.trusted }

  /// Whether the last desk composed had a trusted surface in it: its pixels stay in the shadow (and on the GPU's shown
  /// target) until the next compose, so neither is read out meanwhile (`capture` on the boot framebuffer, `pixel`).
  var shadowSecurity = ShadowSecurity()

  /// Composes the damage into the shadow, and copies it to the framebuffer.
  func render() {
    let began = Clock.monotonic()
    // A window moved to another output is at its scale (D203), and told.
    apply(scene.settleScales())
    refreshFrames()
    refreshClocks()
    lateGPU()
    reopenGPU()
    parts.prepared = Clock.monotonic() - began
    var d = scene.takeDamage()
    guard !d.isEmpty else { return }
    shadowSecurity.composed(trusted: trusted, locked: scene.locked, panel: scene.promptLayout?.panel)
    // A frame the GPU draws into a target the display shows as it is: no copy, nothing read by the CPU. It is shown
    // after the state's lock is dropped (`showDirect`): the driver's present returns at the display's latch, up to a
    // frame later, and a window's present waits for the lock.
    if directOn, !directFailed, let g = gpu, let sink = framebuffer.display, let back = sink.directBack() {
      if g.renderDirect(scene, into: back.index) {
        (parts.build, parts.gpu) = (g.lastBuild, g.lastDraw)
        sink.directDrawn(back.image, secure: trusted)
        directShow = back.image
        frames += 1
        reopen.drew()
        return
      }
      // It failed: the shadow wasn't kept up, so the CPU path draws the whole desk this time.
      gpuFailed(g.failure ?? "?")
      d = Radharc.Rect(x: 0, y: 0, width: scene.width, height: scene.height)
    }
    directFailed = false
    // The GPU's (D121) where there is one, else the CPU's.
    var drawn = false
    if let g = gpu {
      drawn = unsafe g.render(scene, damage: d, into: shadow)
      if drawn {
        reopen.drew()
        (parts.build, parts.gpu, parts.read) = (g.lastBuild, g.lastDraw, g.lastReadback + g.lastShadowCopy)
      } else {
        // The shadow may lack what the lost renderer held: the whole desk.
        gpuFailed(g.failure ?? "?")
        d = Radharc.Rect(x: 0, y: 0, width: scene.width, height: scene.height)
      }
    }
    if !drawn {
      let font = Font.spleen8x16
      unsafe scene.compose(d, into: shadow, stride: scene.width) { c in
        var rows = InlineArray<16, UInt8>(repeating: 0)
        guard let g = font.glyph(c) else { return rows }
        for y in 0..<16 { rows[y] = UInt8(truncatingIfNeeded: font.row(g, y) >> 24) }
        return rows
      }
    }
    let composed = Clock.monotonic()
    unsafe framebuffer.copy(d, from: shadow, width: scene.width, secure: trusted)
    parts.copied = Clock.monotonic() - composed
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
        // fullscreen or a tiled window, a menu bar's width) is the fewest logical pixels that reach its pixels.
        let exact = sw.map { !($0.desktop || $0.fullscreen || $0.tiled || $0.isBar) } ?? true
        ws.lastScaling = RadharcIPC.Scaling(
          seq: seq, width: UInt32(exact ? UIScale.logical(w, scale) : UIScale.logicalCovering(w, scale)),
          height: UInt32(exact || sw?.isBar == true ? UIScale.logical(h, scale) : UIScale.logicalCovering(h, scale)), scale: UInt32(scale))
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
      case .barPlace(let id, let place):
        guard let ws = window(id) else { continue }
        ws.barPlace = RadharcIPC.MenuBarPlace(place)
        if ws.server != 0 { dispatcher.wake(ws.server) }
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

  /// Whether the user has menu bars at the top of the screen
  /// (`Appearance:MenuBar`), and how tall one is in the theme in force.
  var menuBarOnScreen = false
  var menuBarHeight = UI.menuBarHeight(.base)
  func settleMenuBar() {
    apply(scene.setMenuBar(height: menuBarOnScreen ? menuBarHeight : 0))
    noteChanges()
    wake()
  }

  func setTheme(_ theme: Theme, generation: UInt64, own: [OpenType.Font]) {
    menuBarHeight = UI.menuBarHeight(theme)
    settleMenuBar()
    themeGeneration = generation
    themeSince = latches
    scene.decorations = Decorations(theme)
    scene.closeMenu()
    guard !faces.isEmpty else { return }
    if drawer == nil { drawer = FrameDrawer(self) }
    drawer?.use(Painter(theme: theme, fonts: Fonts(theme: theme, own: own, from: faces),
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
    // Put on its window now, which damages it: the latch thread sleeps through a wake with nothing damaged (`due`), and a
    // frame only kept here waited, on a still screen, until something else was drawn.
    refreshFrames()
    wake()
  }

  // MARK: The window menu (WindowMenu.swift)

  /// Opens window `id`'s menu, which has the keys and the pointer until it
  /// is shut; whether it did. (Under the lock, as the rest here.)
  func openMenu(_ id: UInt32, byKey: Bool) -> Bool {
    guard let drawer else { return false }
    apply(scene.cancelDrag())
    guard let facts = scene.openMenu(id, byKey: byKey) else { return false }
    takeInput(self)
    // The keys that do the same: the chords held now, by what `Chords` says they do.
    var keys: [(line: String, text: String)] = []
    for c in desk.chordMap where desk.chords.contains(where: { $0.chord.code == c.key.code && $0.chord.modifiers == c.key.modifiers }) {
      keys.append((c.action, c.key.text))
    }
    drawer.ask(menu: facts, keys: keys)
    wake()
    return true
  }

  /// The open menu's levels, drawn.
  func drawn(_ levels: [MenuLevel], menu serial: UInt64) {
    scene.showMenu(serial, levels)
    wake()
  }

  /// The menu was left, with a line for `ctl` if something was chosen; one
  /// shut meanwhile does nothing.
  func menuLeft(_ serial: UInt64, _ line: String?) {
    guard scene.menuOf != 0, scene.menuSerial == serial else { return }
    scene.closeMenu()
    if let line, !deskVerb(line, self) { print("radharc: window menu: \(line): refused") }
    wake()
  }

  /// An event while the menu is open: it is the menu's, but for the chords,
  /// and no window hears it.
  func menuHears(_ e: InputEvent) {
    let serial = scene.menuSerial
    switch e.kind {
    case .keyDown, .keyUp:
      keys += 1
      if chordTaken(e, self) { return }
      guard e.kind == .keyDown else { return }
      desk.consumed.append(e.code)
      if let input = WindowMenuInput.key(usage: e.code) { drawer?.ask(menu: serial, hears: input) }
    case .pointerMotion, .pointerAbsolute:
      pointer += 1
      _ = e.kind == .pointerMotion ? scene.moveBy(Int(e.ax), Int(e.ay)) : scene.moveTo(Int(e.x), Int(e.y))
      let at = scene.menuPointer
      drawer?.ask(menu: serial, hears: .move(x: at.x, y: at.y))
    case .buttonDown, .buttonUp:
      pointer += 1
      buttons += 1
      if e.kind == .buttonDown { desk.menuButtons.append(e.code) }
      drawer?.ask(menu: serial, hears: e.kind == .buttonDown ? .press : .release)
    case .wheel: pointer += 1
    case .lost: break
    }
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
      for w in watchers { w.tree.ready(w.idle) }
    }
    if lockAfter > 0, !scene.locked, now - lastInput >= lockAfter { _ = lockScreen(now: now) }
    if trial.expire(now) { desk.ask(.endTrials) }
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
    for w in watchers { w.tree.ready(w.idle) }
  }

  /// Input came (before it is routed): the desktop is active again.
  func input(_ now: Int64) {
    lastInput = now
    guard idle else { return }
    idle = false
    for w in watchers { w.tree.ready(w.idle) }
    wake()  // the idle deadline is armed again
  }

  /// A `capture` channel came or went: whoever reads `capturing` is told.
  func noteCapturing() {
    for w in watchers { w.tree.ready(w.capturing) }
  }

  /// After a latch: the pacing's p99 lateness, told when it moves 100 us.
  func notePacing() {
    let p = pacingP99
    guard p > pacingShown ? p - pacingShown >= 100 : pacingShown - p >= 100 else { return }
    pacingShown = p
    for w in watchers { w.tree.ready(w.pacing) }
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
    if id == volumeAsk {
      volumeTyped = true
      try? volumeBell.add(1)
      return
    }
    if desk.answered(id, reply) { return }
    if let i = asks.firstIndex(where: { $0.id == id }) {
      let ask = asks.remove(at: i)
      ask.reply = reply
      if let node = ask.node { ask.tree.ready(node) }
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

/// What the chooser is told: to begin a question in `view`, or (no view) that one is over.
final class ChooserJob: @unchecked Sendable {
  let id: UInt64
  let begins: Bool
  var view: RadharcIPC.Opened?
  var mode = RadharcIPC.ChooseMode.open
  var types: [String] = []
  var name = "", app = ""
  init(id: UInt64) {
    self.id = id
    begins = false
    view = nil
  }
  init(id: UInt64, view: consuming RadharcIPC.Opened, mode: RadharcIPC.ChooseMode, types: [String], name: String, app: String) {
    self.id = id
    begins = true
    self.view = consume view
    self.mode = mode
    self.types = types
    self.name = name
    self.app = app
  }
}

/// One `choose` question on the trusted prompt: its window and its embedded
/// chooser view.
final class ChooserAsk: @unchecked Sendable {
  let id: UInt64
  let window: UInt32
  let view: UInt32
  var confirming = false
  init(id: UInt64, window: UInt32, view: UInt32) {
    self.id = id
    self.window = window
    self.view = view
  }
}

struct ChooserProviderSession: RadharcIPC.ChooserProviderHandler {
  let state: State
  func register(chooser: consuming Handle) {
    let raw = chooser.release()
    state.chooserLock.withLock { state.chooser = .some(RadharcIPC.ChooserClient(channel: Handle(raw: raw))) }
  }
}

/// One open of `prompt`: the question it asked (0 until it writes one),
/// and its answer once given.
final class PromptAsk: @unchecked Sendable {
  let tree: NodeTree
  var node: TreeNode?
  var id: UInt64 = 0
  var reply: [UInt8]?
  var read = false
  init(tree: NodeTree, node: TreeNode?) {
    self.tree = tree
    self.node = node
  }
}

/// One channel at `snarf` or a clipboard file: what it reads, taken from
/// the entry at its first read, and what it writes, collected until it
/// closes.
final class ClipChannel: @unchecked Sendable {
  var bytes: [UInt8]?
  var at = 0
  var writer: ClipWriter
  var refused = false
  init(snarf: Bool) { writer = ClipWriter(snarf: snarf) }
}

/// What a clipboard channel reads.
enum ClipSource {
  /// `snarf`'s text.
  case text
  /// A representation, by its name in `clip`.
  case named(String)
  case nothing
}

/// The clipboard's channel for `client`: reading `source` if it may
/// (D112), and writing an entry (`snarf`'s text or `clip/new`'s entry;
/// nil: not writable), committed when the channel closes.
func clipChannel(_ state: State, client: String, reads source: ClipSource, writes snarf: Bool?) -> NodeStreamChannel {
  let c = ClipChannel(snarf: snarf ?? false)
  let write: (([UInt8]) throws(NodeError) -> UInt32?)? =
    snarf == nil
    ? nil
    : { (bytes: [UInt8]) throws(NodeError) -> UInt32? in
      guard !c.refused else { throw .invalid }
      do throws(ClipRefusal) { try c.writer.write(bytes) } catch {
        c.refused = true
        print("radharc: clip: \(client): \(error.reason)")
        throw .invalid
      }
      return UInt32(bytes.count)
    }
  return NodeStreamChannel(take: { (max: Int) throws(NodeError) -> [UInt8]? in
    if case .nothing = source { return [] }
    return try state.lock.withLock { () throws(NodeError) -> [UInt8]? in
      state.clip.expire(now: Clock.monotonic())
      guard state.scene.mayRead(client: client) else {
        state.clipRefused += 1
        throw .denied
      }
      if c.bytes == nil {
        switch source {
        case .text: c.bytes = state.clip.text
        case .named(let name): c.bytes = state.clip.bytes(named: name) ?? []
        case .nothing: c.bytes = []
        }
      }
      let bytes = c.bytes ?? []
      let end = min(bytes.count, c.at + max)
      defer { c.at = end }
      return Array(bytes[c.at..<end])
    }
  }, write: write, closed: {
    guard c.writer.wrote, !c.refused else { return }
    let entry: ClipEntry
    do throws(ClipRefusal) { entry = try c.writer.finish() } catch {
      print("radharc: clip: \(client): \(error.reason)")
      return
    }
    let now = Clock.monotonic()
    let readers = state.lock.withLock { () -> [(NodeTree, TreeNode)] in
      state.clip.commit(entry, now: now)
      guard !entry.secret else { return [] }
      // Who wrote it (D117): its window's app, and the title of its
      // focused window, or its first.
      let own = state.scene.windows.filter { !$0.isView && same($0.owner, client) }
      let w = own.first { $0.id == state.scene.focused } ?? own.first
      let app = w.map { $0.app.isEmpty ? client : $0.app } ?? client
      state.clipFeed.add(entry, seq: state.clip.commits, source: app, origin: w?.title ?? "")
      return state.clipReaders
    }
    for (tree, node) in readers { tree.ready(node) }
    // A secret entry is cleared after its life: by `tick` (each latch), and before any read or commit sees it.
  })
}

/// One channel at `lock` (D118): ready once it says so.
final class LockChannel: @unchecked Sendable {
  var ready = false
  var sent = ""
}

/// A `lock` channel: reads `locked` or `unlocked`, each read waiting for
/// a change; takes `ready [user=NAME]` and, once ready, `unlock`.
func lockChannel(_ state: State, client: String) -> NodeStreamChannel {
  let c = LockChannel()
  state.lock.withLock { state.lockChannels.append(c) }
  return NodeStreamChannel(take: { (max: Int) throws(NodeError) -> [UInt8]? in
    state.lock.withLock { () -> [UInt8]? in
      let now = state.screenLocked ? "locked\n" : "unlocked\n"
      guard !same(now, c.sent) else { return nil }
      c.sent = now
      return Array(now.utf8.prefix(max))
    }
  }, write: { (bytes: [UInt8]) throws(NodeError) -> UInt32? in
    let word = bytes.split(whereSeparator: { $0 == 0x20 || $0 == 0x0A }).first.map { String(decoding: $0, as: UTF8.self) }
    let ok = state.lock.withLock { () -> Bool in
      if let word, same(word, "ready") {
        c.ready = true
        state.wake()  // the lock's deadline may be armed now
        return true
      }
      guard let word, same(word, "unlock"), c.ready else { return false }
      state.unlockScreen(now: Clock.monotonic())
      return true
    }
    guard ok else {
      print("radharc: lock: \(client): not a word it takes")
      throw .invalid
    }
    return UInt32(bytes.count)
  }, closed: {
    state.lock.withLock { state.lockChannels.removeAll { $0 === c } }
  })
}

/// A `clipboard` channel (D117): each entry committed after it opened
/// that isn't secret, whole, in order; a read waits for the next.
func clipFeedChannel(_ state: State) -> NodeStreamChannel {
  final class Reader: @unchecked Sendable {
    var seq = 0
    var bytes: [UInt8] = []
    var at = 0
  }
  let r = Reader()
  r.seq = state.lock.withLock { state.clip.commits }
  return NodeStreamChannel(take: { (max: Int) throws(NodeError) -> [UInt8]? in
    if r.at == r.bytes.count {
      guard let next = state.lock.withLock({ state.clipFeed.next(after: r.seq) }) else { return nil }
      r.seq = next.seq
      r.bytes = next.bytes
      r.at = 0
    }
    let end = min(r.bytes.count, r.at + max)
    defer { r.at = end }
    return Array(r.bytes[r.at..<end])
  })
}

/// A drag's event for a window, queued for its server.
enum DragEvent {
  case over([String], Int32, Int32)
  case left
  case drop([String], Int32, Int32)
  case ended(Bool)

  /// Where the drag is now, which the next such says again.
  var hover: Bool {
    switch self {
    case .over, .left: true
    case .drop, .ended: false
    }
  }
}

extension WindowState {
  /// For a client that is behind, what is held for it: of each state, the latest. Under the lock. (`chosen` and
  /// `viewsGone` are bounded by what the window asked and embeds.)
  func keepLatest() {
    if pending.count > 1 { pending.removeFirst(pending.count - 1) }
    if let c = pending.last { scalings.removeAll { $0.seq != c.seq } }
    if frames.count > 1 { frames.removeFirst(frames.count - 1) }
    if moves.count > 1 { moves.removeFirst(moves.count - 1) }
    if let last = drags.lastIndex(where: { $0.hover }) {
      var kept: [DragEvent] = []
      for (n, d) in drags.enumerated() where n == last || !d.hover { kept.append(d) }
      drags = kept
    }
  }
}

/// A client's `drag`: an entry in `clip/new`'s form, which starts a drag
/// when the channel closes, if the left button is held on one of the
/// client's windows' content since it pressed there.
func dragChannel(_ state: State, client: String) -> NodeStreamChannel {
  let c = ClipChannel(snarf: false)
  return NodeStreamChannel(take: { _ in [] }, write: { (bytes: [UInt8]) throws(NodeError) -> UInt32? in
    guard !c.refused else { throw .invalid }
    do throws(ClipRefusal) { try c.writer.write(bytes) } catch {
      c.refused = true
      print("radharc: drag: \(client): \(error.reason)")
      throw .invalid
    }
    return UInt32(bytes.count)
  }, closed: {
    guard c.writer.wrote, !c.refused, let entry = try? c.writer.finish() else { return }
    state.lock.withLock {
      let types = entry.representations.map { $0.type }
      for w in state.scene.windows where w.owner.utf8.elementsEqual(client.utf8) {
        guard let effects = state.scene.startDrag(source: w.id, types: types) else { continue }
        state.dragEntry = entry
        state.drags += 1
        state.apply(effects)
        state.noteChanges()
        state.wake()
        return
      }
      print("radharc: drag: \(client): no press held on its windows")
    }
  })
}

/// A representation dropped on one of `client`'s windows, by name, while
/// it may still be read.
func dropChannel(_ state: State, client: String, name: String) -> NodeStreamChannel {
  let c = ClipChannel(snarf: false)
  return NodeStreamChannel(take: { (max: Int) throws(NodeError) -> [UInt8]? in
    try state.lock.withLock { () throws(NodeError) -> [UInt8]? in
      if c.bytes == nil {
        guard let d = state.dropped, let w = state.scene.window(d.window), w.owner.utf8.elementsEqual(client.utf8) else { throw .denied }
        c.bytes = d.entry.representations.first { $0.name.utf8.elementsEqual(name.utf8) }?.bytes ?? []
      }
      let bytes = c.bytes ?? []
      let end = min(bytes.count, c.at + max)
      defer { c.at = end }
      return Array(bytes[c.at..<end])
    }
  })
}

/// The clipboard's representations shown in a client's `clip`.
final class ClipShown: @unchecked Sendable {
  var names: [String] = []
}

func rect(_ a: RadharcIPC.Area) -> Radharc.Rect {
  Radharc.Rect(x: Int(a.x), y: Int(a.y), width: Int(a.width), height: Int(a.height))
}

struct WindowSession: RadharcIPC.WindowHandler {
  let state: State
  let ws: WindowState
  let end: WindowEnd
  /// Its client, as the launcher named it.
  let client: String
  /// Whether its manifest grants `windows shell`: it may take the desktop's role, or a panel's.
  var shell = false

  /// What a client may hold: images a window shares, the bytes of one (stride by height by 4), and windows (views and
  /// popups too) of one client.
  static let maxImages = 64
  static let maxImageBytes = 128 << 20
  static let maxWindows = 128

  func setTitle(_ title: String) {
    state.lock.withLock {
      if let w = state.scene.window(ws.id) {
        state.scene.add(damage: w.frame)
        w.title = title
        state.noteChanges()
        state.wake()
      }
    }
  }

  func addImage(id: UInt32, vmo: consuming Handle, width: UInt32, height: UInt32, stride: UInt32,
                fence: consuming Handle, signal: consuming Handle) throws(RadharcIPC.WindowError)
  {
    let widest = state.lock.withLock { ImageExtent.limit(renderer: state.gpu?.maxImageDimension) }
    guard id != 0, id != Scene.clockImage, width > 0, height > 0, stride >= width, Int(width) <= widest, Int(height) <= widest else {
      throw .invalid
    }
    let bytes = Int(stride) * Int(height) * 4
    guard bytes <= Self.maxImageBytes else { throw .invalid }
    // A new id is one more image; an old one is replaced.
    guard state.lock.withLock({ ws.images.count < Self.maxImages || ws.images.contains { $0.id == id } }) else {
      throw .unavailable
    }
    guard let mapping = try? Mapping(shared: vmo, length: UInt64(bytes), writable: false),
      let counter = try? Counter(memory: fence, signal: signal)
    else {
      throw .invalid
    }
    var pixels = unsafe Pixels(unsafe: mapping.address, width: Int(width), height: Int(height), stride: Int(stride))
    // The VMO too, which the ImageState keeps, for a GPU renderer that samples the image where it lies.
    pixels.vmo = vmo.raw
    pixels.source = state.lock.withLock { () -> UInt64 in
      ImageState.sources += 1
      return ImageState.sources
    }
    let image = ImageState(id: id, bytes: bytes, vmo: vmo, mapping: mapping, fence: counter)
    let admitted = state.lock.withLock { () -> Bool in
      var count = 0, held = 0
      for other in state.windows where state.scene.window(other.id).map({ same($0.owner, client) }) ?? false {
        for i in other.images where !(other.id == ws.id && i.id == id) {
          count += 1
          held += i.bytes
        }
      }
      guard ImageBudget.admits(count: count, bytes: held, adding: bytes) else { return false }
      ws.images.removeAll { $0.id == id }
      state.scene.window(ws.id)?.images.removeAll { $0.id == id }
      ws.images.append(image)
      state.scene.window(ws.id)?.images.append((id, pixels))
      return true
    }
    guard admitted else { throw .unavailable }
  }

  func removeImage(id: UInt32) {
    state.lock.withLock {
      // Shown: free from that present on (it's read no more).
      if let r = ws.presents.remove(image: id) { state.apply([r], ws) }
      ws.images.removeAll { $0.id == id }
      state.scene.window(ws.id)?.images.removeAll { $0.id == id }
    }
  }

  func tagImage(id: UInt32, tag: RadharcIPC.PixelTag) throws(RadharcIPC.WindowError) {
    // Only sRGB is composed until each output has its colour (D110).
    guard tag.transfer == .srgb else { throw .transfer }
    guard tag.primaries == .bt709 else { throw .primaries }
    let found = state.lock.withLock { state.scene.tag(window: ws.id, image: id, alpha: tag.alpha) }
    guard found else { throw .noImage }
  }

  func setFullscreen(_ on: Bool) throws(RadharcIPC.WindowError) {
    try change { state.scene.setFullscreen(ws.id, on) }
  }

  func present(seq: UInt64, width: UInt32, height: UInt32, layers: [RadharcIPC.Layer], damage: [RadharcIPC.Area],
               acquire: Int64, number: Int64) throws(RadharcIPC.WindowError)
  {
    let d: Radharc.Rect? = damage.isEmpty ? nil : damage.dropFirst().reduce(rect(damage[0])) { $0.union(rect($1)) }
    let q = QueuedPresent(seq: seq, size: (Int(width), Int(height)),
                          layers: layers.map { Layer(image: $0.image, color: $0.color, rect: rect($0.area)) }, damage: d,
                          acquire: acquire, number: number, used: layers.map { $0.image }.filter { $0 != 0 })
    let taken = state.lock.withLock { () -> Bool in
      var q = q
      q.theme = ws.drawingTheme
      // A mailbox window's presents before the newest drawn are replaced here, their images free at once.
      var releases: [ImageRelease] = []
      let before = ws.presents.replaced
      guard ws.presents.take(q, drawn: { state.isDrawn($0, ws) }, releases: &releases) else { return false }
      state.apply(releases, ws)
      state.replacedPresents += ws.presents.replaced - before
      if let k = ws.keyAt, ws.keyDrawn == nil { ws.keyDrawn = Clock.monotonic() - k.time }
      return true
    }
    guard taken else { throw .noCredit }
    state.wake()
  }

  func place(x: Int32, y: Int32) throws(RadharcIPC.WindowError) {
    try change { state.scene.place(ws.id, x: Int(x), y: Int(y)) }
  }

  func setRole(_ role: RadharcIPC.WindowRole) throws(RadharcIPC.WindowError) {
    // The desktop's role is the shell's (`grant windows shell`); giving it up is anyone's.
    guard shell || role != .desktop else { throw .unavailable }
    try change { state.scene.setDesktop(ws.id, role == .desktop) }
  }

  func setPanel(_ on: Bool) throws(RadharcIPC.WindowError) {
    guard shell || !on else { throw .unavailable }
    try change { state.scene.setPanel(ws.id, on) }
  }

  func openPopup(title: String, x: Int32, y: Int32, width: UInt32, height: UInt32)
    throws(RadharcIPC.WindowError) -> RadharcIPC.Opened
  {
    guard width >= 1, height >= 1, Int(width) <= state.scene.width, Int(height) <= state.scene.height else {
      throw .invalid
    }
    return try startWindow(state: state, client: client, title: title, width: width, height: height,
                           kind: .popup(owner: ws.id, x: Int(x), y: Int(y)), shell: shell)
  }

  func setPopupArea(x: Int32, y: Int32, width: UInt32, height: UInt32) throws(RadharcIPC.WindowError) {
    guard width >= 1, height >= 1, Int(width) <= state.scene.width, Int(height) <= state.scene.height else {
      throw .invalid
    }
    try change { state.scene.setPopupArea(ws.id, x: Int(x), y: Int(y), width: Int(width), height: Int(height)) }
  }

  func listID() -> UInt32 { ws.id }

  func choose(mode: RadharcIPC.ChooseMode, types: [String], name: String) throws(RadharcIPC.WindowError) {
    // One at a time: asked, or chosen and not yet taken.
    let already = state.lock.withLock { state.choosers.contains { $0.window == ws.id } || ws.chosenFile != 0 }
    if already { throw .invalid }
    let hasChooser = state.chooserLock.withLock {
      guard state.chooser != nil else { return state.chooserOut }
      // Gone, its session has ended.
      guard (try? state.chooser!.connection.attach()) != nil,
        (try? Signal.wait(state.chooser!.connection.signal, mask: IPCSession.ended, deadline: 1)) == nil
      else {
        state.chooser = nil
        return false
      }
      return true
    }
    guard hasChooser else { throw .unavailable }
    let (w, h, app, qid) = state.lock.withLock {
      let out = state.scene.promptOutput
      let k = PromptLayout.scale(ui: out.scale)
      let cw = max(1, min(PromptLayout.width * k, out.area.width) - 2 * PromptLayout.margin * k)
      let a = state.scene.window(ws.id)?.app ?? ""
      return (UInt32(cw), UInt32(PromptLayout.chooserHeight * k), a.isEmpty ? client : a, state.scene.newPromptID())
    }
    var viewID: UInt32 = 0
    var opened: RadharcIPC.Opened? = try startWindow(state: state, client: "tracker",
                                                     title: mode == .save ? "Save File" : "Open File",
                                                     width: w, height: h, kind: .view, onID: { viewID = $0 })
    guard let view = opened.take() else { throw .unavailable }
    state.lock.withLock {
      let q = PromptQuestion(choosing: mode == .save, id: qid, asker: client, app: app, types: types, view: viewID)
      state.choosers.append(ChooserAsk(id: qid, window: ws.id, view: viewID))
      state.asked += 1
      state.scene.ask(q, now: Clock.monotonic(), from: ws.id)
      state.wake()
    }
    state.tellChooser(ChooserJob(id: qid, view: view, mode: mode, types: types, name: name, app: app))
  }

  func takeChosen() throws(RadharcIPC.WindowError) -> Handle {
    let raw = state.lock.withLock { () -> UInt64 in
      let r = ws.chosenFile
      ws.chosenFile = 0
      return r
    }
    guard raw != 0 else { throw .unavailable }
    return Handle(raw: raw)
  }

  /// Radharc draws the time in `area` of this window's content (D114);
  /// an empty area takes it away.
  func drawnIn(generation: UInt64) { state.lock.withLock { ws.drawingTheme = generation } }

  func showClock(area: RadharcIPC.Area, hours24: Bool) throws(RadharcIPC.WindowError) {
    guard area.width >= 0, area.height >= 0, area.width <= 8192, area.height <= 8192 else { throw .invalid }
    state.lock.withLock {
      let shown = area.width > 0 && area.height > 0
      state.scene.setClock(ws.id, area: shown ? rect(area) : nil, hours24: hours24)
      ws.clockFaces = []
      ws.clockAsked = []
      state.tick(Clock.monotonic())
      state.refreshClocks()
      state.wake()
    }
  }

  func acceptDrag(types: [String]) {
    state.lock.withLock {
      state.scene.acceptDrag(ws.id, types: types)
      state.wake()
    }
  }

  func setApp(_ name: String) {
    // Spatial memory (D116): the app's first window opens where its last
    // one closed, read off the lock.
    // (Read by the desk's worker, not here: this is the dispatcher's thread, which serves every client.)
    state.lock.withLock {
      guard let w = state.scene.window(ws.id), !w.app.utf8.elementsEqual(name.utf8) else { return }
      w.app = name
      if !name.isEmpty { state.desk.ask(.place(window: ws.id, app: name)) }
      state.noteChanges()
      state.wake()
    }
  }

  /// A view's token: its page, to read. Copies of it name the same view.
  func viewToken() throws(RadharcIPC.WindowError) -> Handle {
    guard let token = ws.token, let page = try? token.memory.duplicate(Rights.mapRead | Rights.grant) else { throw .invalid }
    return page
  }

  /// Shows the view whose token this is at `area` of this window's content.
  func embed(_ token: consuming Handle, id: UInt32, area: RadharcIPC.Area) throws(RadharcIPC.WindowError) {
    guard area.width > 0, area.height > 0, area.width <= 8192, area.height <= 8192,
      let mapping = try? Mapping(shared: token, length: ViewToken.bytes, writable: false)
    else { throw .invalid }
    // A random value written to each view's page shows through the token only on the view it is of: no page but that one has it, and
    // whoever gave another can't guess it.
    let found = state.lock.withLock { () -> UInt32? in
      for v in state.windows {
        guard let page = v.token, let random = try? CPRNG.draw(count: 8) else { continue }
        let mark = random.reduce(0) { $0 << 8 | UInt64($1) }
        store64(page.mapping.base, mark)
        if ath_load64(mapping.base) == mark { return v.id }
      }
      return nil
    }
    _ = consume mapping
    guard let view = found else { throw .invalid }
    try change { state.scene.embed(host: ws.id, view: view, id: id, area: rect(area)) }
  }

  func placeEmbedding(id: UInt32, area: RadharcIPC.Area) throws(RadharcIPC.WindowError) {
    guard area.width > 0, area.height > 0, area.width <= 8192, area.height <= 8192 else { throw .invalid }
    try change { state.scene.placeEmbedding(host: ws.id, id: id, area: rect(area)) }
  }

  func unembed(id: UInt32) {
    state.lock.withLock {
      state.scene.unembed(host: ws.id, id: id)
      state.noteChanges()
      state.wake()
    }
  }

  /// A change to the scene: its effects (nil: no such window) applied.
  func change(_ verb: () -> [SceneEffect]?) throws(RadharcIPC.WindowError) {
    let ok = state.lock.withLock { () -> Bool in
      guard let effects = verb() else { return false }
      state.apply(effects)
      state.noteChanges()
      state.wake()
      return true
    }
    guard ok else { throw .invalid }
  }

  func setLatency(frames: UInt32) throws(RadharcIPC.WindowError) {
    guard frames >= 1 && frames <= 3 else { throw .invalid }
    state.lock.withLock { ws.presents.latency = Int(frames) }
  }

  func setPresentMode(_ mode: RadharcIPC.PresentMode) {
    state.lock.withLock { ws.presents.mode = mode }
  }

  func setLimits(flags: UInt32, minWidth: UInt32, minHeight: UInt32) throws(RadharcIPC.WindowError) {
    // A least that no screen could hold is no least.
    guard Int(minWidth) <= state.scene.width, Int(minHeight) <= state.scene.height else { throw .invalid }
    try change { state.scene.setLimits(ws.id, flags: flags, minWidth: Int(minWidth), minHeight: Int(minHeight)) }
  }

  /// The client draws at the UI scale (D203): it hears a `scaling` before each configure from now on, and one now.
  func heard(events: UInt32) {
    state.lock.withLock {
      ws.flow.heard(events)
      if ws.server != 0 { state.dispatcher.wake(ws.server) }
    }
  }

  func acceptMenuBarPlace() -> RadharcIPC.MenuBarPlace {
    state.lock.withLock { RadharcIPC.MenuBarPlace(state.scene.hearBarPlace(ws.id) ?? BarPlace()) }
  }

  func openMenuBar(title: String) throws(RadharcIPC.WindowError) -> RadharcIPC.Opened {
    try startWindow(state: state, client: client, title: title, width: 1, height: 1, kind: .menuBar(owner: ws.id), shell: shell)
  }

  func acceptScaling() {
    state.lock.withLock {
      ws.aware = true
      ws.sendLast = true
      if ws.server != 0 { state.dispatcher.wake(ws.server) }
    }
  }
}

extension RadharcIPC.MenuBarPlace {
  init(_ p: BarPlace) { self.init(height: UInt32(p.height), width: UInt32(p.width), screenHeight: UInt32(p.screenHeight)) }
}

/// Held by a window's server: when the client closes it, the window goes.
final class WindowEnd: @unchecked Sendable {
  let state: State
  let id: UInt32
  init(state: State, id: UInt32) {
    self.state = state
    self.id = id
  }
  deinit {
    let state = self.state, id = self.id
    state.lock.withLock {
      if let w = state.scene.window(id) { keepFrame(w, state) }
      state.apply(state.scene.close(id))
      // Any unclaimed chosen file goes with it.
      if let ws = state.windows.first(where: { $0.id == id }), ws.chosenFile != 0 { _ = Handle(raw: ws.chosenFile) }
      for c in state.choosers where c.window == id || (c.view == id && !c.confirming) {
        state.scene.withdraw(c.id, now: Clock.monotonic())
        state.finishChooser(c, file: nil)
      }
      state.choosers.removeAll { $0.window == id || ($0.view == id && !$0.confirming) }
      state.windows.removeAll { $0.id == id }
      state.noteChanges()
      state.wake()
    }
  }
}

/// The launcher's side: a tree for each client.
struct RadharcClients: LaunchIPC.ClientsHandler {
  let dispatcher: IPCDispatcher
  let populate: (NodeTree, String, [String]) -> Void
  func open(client: String, grants: [String], node: consuming Handle) throws(LaunchIPC.ClientsError) {
    // The prompt, the chooser, layouts, shortcuts, the clipboard's entries
    // and the lock (D111, D116, D117, D118); the other gated services come
    // later.
    let known = ["prompt", "chooser", "layout", "shortcuts", "capture", "clipboard", "lock", "shell", "manage"]
    guard grants.allSatisfy({ g in known.contains { same($0, g) } }) else { throw .refused }
    let tree = NodeTree(dispatcher: dispatcher)
    populate(tree, client, grants)
    do throws(Status) { try tree.serve(node) } catch { throw .refused }
  }
}

struct CompositorSession: RadharcIPC.CompositorHandler {
  let state: State
  /// The console's connection says when it ends (`ConsoleHandover`).
  var end: ConsoleEnd?
  /// Who this connection is (the launcher named it: Radharc serves each
  /// client its own tree).
  let client: String
  /// Whether its manifest grants `windows shell`: its windows may take the desktop's or a panel's role.
  var shell = false

  func screen() -> RadharcIPC.ScreenInfo {
    state.lock.withLock {
      RadharcIPC.ScreenInfo(width: UInt32(state.scene.width), height: UInt32(state.scene.height),
                            windows: UInt32(state.windows.count))
    }
  }

  func open(title: String, width: UInt32, height: UInt32) throws(RadharcIPC.WindowError) -> RadharcIPC.Opened {
    guard width >= 16, height >= 16, Int(width) <= state.scene.width, Int(height) <= state.scene.height else {
      throw .invalid
    }
    return try startWindow(state: state, client: client, title: title, width: width, height: height, kind: .normal, shell: shell)
  }

  /// A view (M6j): a window shown only where another embeds its token.
  func openView(title: String, width: UInt32, height: UInt32) throws(RadharcIPC.WindowError) -> RadharcIPC.Opened {
    guard width >= 1, height >= 1, width <= 8192, height <= 8192 else { throw .invalid }
    return try startWindow(state: state, client: client, title: title, width: width, height: height, kind: .view, shell: shell)
  }
}

/// A window's kind as it opens: a window, a view (M6j), a popup of a
/// window at a place in its content (M6m), or its menu bar.
enum WindowKind {
  case normal
  case view
  case popup(owner: UInt32, x: Int, y: Int)
  /// A window's menu bar at the top of the screen, where Radharc has it.
  case menuBar(owner: UInt32)
}

/// Opens a window of `kind` for `client`: its scene window, its input
/// ring, and its server; the first configure goes back in the reply.
func startWindow(state: State, client: String, title: String, width: UInt32, height: UInt32, kind: WindowKind,
                 shell: Bool = false, onID: ((UInt32) -> Void)? = nil) throws(RadharcIPC.WindowError)
  -> RadharcIPC.Opened
{
  var refused = false
  do throws(Status) {
    let memory = try Memory.create(pages: UInt64(WindowInput.memoryBytes / 4096))
    let mapping = try Mapping(memory, length: UInt64(WindowInput.memoryBytes))
    // (GRANT, which a handle needs to be sent, is the client's too: a message can't take it away.)
    let shared = try memory.duplicate(Rights.mapRead | Rights.mapWrite | Rights.grant)
    var token: ViewToken?
    if case .view = kind { token = try ViewToken() }
    let doorbell = try Signal.create()
    let theirs = try doorbell.duplicate(Rights.wait | Rights.grant)
    guard let io = InputOut(mapping: mapping, doorbell: doorbell) else { throw Status.invalid }
    let channel = try state.dispatcher.pair()
    let opened = state.lock.withLock { () -> (WindowState, RadharcIPC.Configure)? in
      // A client may hold only so many windows (views and popups too).
      guard state.scene.windows.filter({ same($0.owner, client) }).count < WindowSession.maxWindows else { return nil }
      let made: (SceneWindow, [SceneEffect])?
      switch kind {
      case .normal: made = state.scene.open(title: title, width: Int(width), height: Int(height))
      case .view: made = state.scene.openView(title: title, width: Int(width), height: Int(height))
      case .popup(let owner, let x, let y):
        made = state.scene.openPopup(owner: owner, title: title, x: x, y: y, width: Int(width), height: Int(height))
      case .menuBar(let owner): made = state.scene.openMenuBar(owner: owner, title: title)
      }
      guard let (w, effects) = made else { return nil }
      w.owner = client
      let ws = WindowState(id: w.id, io: io, token: token)
      state.windows.append(ws)
      state.apply(effects)
      let first = ws.pending.removeFirst()  // the first configure goes back in the reply
      ws.scalings.removeAll()
      state.noteChanges()
      state.wake()
      return (ws, first)
    }
    guard let (ws, first) = opened else {
      refused = true
      throw Status.unsupported
    }
    onID?(ws.id)
    let server = RadharcIPC.WindowServer(channel: channel.b,
                                         impl: WindowSession(state: state, ws: ws, end: WindowEnd(state: state, id: ws.id),
                                                             client: client, shell: shell))
    let id = try state.dispatcher.add(server) { (s: inout RadharcIPC.WindowServer<WindowSession>) throws(IPCError<Never>) in
      var scaling: (aware: Bool, scalings: [RadharcIPC.Scaling], last: RadharcIPC.Scaling, sendLast: Bool) = (false, [], ws.lastScaling, false)
      // Each event is counted before it is written, so that its report can't come first.
      func counted() { state.lock.withLock { ws.flow.sent() } }
      // The ring's count of the events the client hasn't taken is the truth, asked when the client says it read
      // (`heard`, only a wake-up) and when this end has stopped.
      if state.lock.withLock({ ws.flow.needsCount }) {
        let n = s.connection.unread
        state.lock.withLock { ws.flow.counted(n) }
      }
      let barPlace = state.lock.withLock { () -> RadharcIPC.MenuBarPlace? in
        guard !ws.flow.behind else { return nil }
        defer { ws.barPlace = nil }
        return ws.barPlace
      }
      if let barPlace {
        counted()
        try RadharcIPC.WindowEventSender.sendMenuBarPlace(barPlace, on: s.connection)
      }
      let (pending, frames, moves, gone, closeAsked, drags, chosen) = state.lock.withLock {
        () -> ([RadharcIPC.Configure], [RadharcIPC.Frame], [(x: Int32, y: Int32)], [UInt32], Bool, [DragEvent], [Bool]) in
        // A client that isn't reading is sent nothing more; `heard` wakes this again.
        if ws.flow.behind {
          ws.keepLatest()
          return ([], [], [], [], false, [], [])
        }
        // Many can be held before this runs (another's calls that all came first): not all of them are sent past the limit.
        if ws.flow.passes(with: ws.pending.count + ws.scalings.count + ws.frames.count + ws.drags.count) { ws.keepLatest() }
        scaling = (ws.aware, ws.scalings, ws.lastScaling, ws.sendLast)
        defer {
          ws.pending = []
          ws.scalings = []
          ws.sendLast = false
          ws.frames = []
          ws.moves = []
          ws.viewsGone = []
          ws.closeAsked = false
          ws.drags = []
          ws.chosen = []
        }
        return (ws.pending, ws.frames, ws.moves, ws.viewsGone, ws.closeAsked, ws.drags, ws.chosen)
      }
      for d in drags {
        counted()
        switch d {
        case .over(let types, let x, let y): try RadharcIPC.WindowEventSender.sendDragOver(types: types, x: x, y: y, on: s.connection)
        case .left: try RadharcIPC.WindowEventSender.sendDragLeft(on: s.connection)
        case .drop(let types, let x, let y): try RadharcIPC.WindowEventSender.sendDrop(types: types, x: x, y: y, on: s.connection)
        case .ended(let dropped): try RadharcIPC.WindowEventSender.sendDragEnded(dropped: dropped, on: s.connection)
        }
      }
      for ch in chosen {
        counted()
        try RadharcIPC.WindowEventSender.sendChosen(ch, on: s.connection)
      }
      for g in gone {
        counted()
        try RadharcIPC.WindowEventSender.sendViewGone(g, on: s.connection)
      }
      // The configure in force again, for a client that has just asked to hear its scale (D203); then each configure, its scale first.
      if scaling.aware && scaling.sendLast && !pending.contains(where: { $0.seq == scaling.last.seq }) {
        counted()
        try RadharcIPC.WindowEventSender.sendScaling(scaling.last, on: s.connection)
      }
      for c in pending {
        if scaling.aware, let k = scaling.scalings.last(where: { $0.seq == c.seq }) ?? (scaling.last.seq == c.seq ? scaling.last : nil) {
          counted()
          try RadharcIPC.WindowEventSender.sendScaling(k, on: s.connection)
        }
        counted()
        try RadharcIPC.WindowEventSender.sendConfigure(c, on: s.connection)
      }
      for f in frames {
        counted()
        try RadharcIPC.WindowEventSender.sendFrame(f, on: s.connection)
      }
      // Only where it is now.
      if let m = moves.last {
        counted()
        try RadharcIPC.WindowEventSender.sendMoved(x: m.x, y: m.y, on: s.connection)
      }
      if closeAsked {
        counted()
        try RadharcIPC.WindowEventSender.sendCloseRequested(on: s.connection)
      }
    }
    state.lock.withLock {
      ws.server = id
      if !ws.pending.isEmpty || !ws.frames.isEmpty || ws.barPlace != nil { state.dispatcher.wake(id) }
    }
    return RadharcIPC.Opened(window: channel.a, input: shared, doorbell: theirs, first: first)
  } catch {
    throw refused ? .invalid : .unavailable
  }
}

/// Held by a `windows` server: when its client goes, so does the subscriber.
final class SubscriberEnd: @unchecked Sendable {
  let state: State
  let key: UInt64
  init(state: State, key: UInt64) {
    self.state = state
    self.key = key
  }
  deinit {
    let state = self.state, key = self.key
    state.lock.withLock { state.subscribers.removeAll { $0.key == key } }
  }
}

struct WindowsSession: RadharcIPC.WindowsHandler {
  let state: State
  let end: SubscriberEnd
  /// Its client, as the launcher named it, and whether its manifest grants `windows manage`. Without it a client sees
  /// and works on the windows it owns, and none of the desk's verbs are its.
  let client: String
  let manage: Bool

  /// Whether the client may see and work on window `id` (under the lock). Two programs of one name share an owner.
  func mine(_ id: UInt32) -> Bool {
    manage || state.scene.window(id).map { same($0.owner, client) } == true
  }

  /// `news` as this client may see it (the list the subscribers are told of, held back to its own windows).
  func visible(_ news: [RadharcIPC.WindowInfo]) -> [RadharcIPC.WindowInfo] {
    manage ? news : state.lock.withLock { news.filter { mine($0.id) } }
  }

  /// One `changed` for this connection: now if the list changed since it last heard, else at the next change.
  /// A connection that never asks is sent nothing, so one that only calls never fills with events.
  func watch() {
    state.lock.withLock {
      guard let i = state.subscribers.firstIndex(where: { $0.key == end.key }) else { return }
      state.subscribers[i].asked = true
      if state.subscribers[i].sent != state.listGeneration { state.dispatcher.wake(state.subscribers[i].server) }
    }
  }

  func list() -> [RadharcIPC.WindowInfo] { state.lock.withLock { state.windowList().filter { mine($0.id) } } }

  func entries() -> [RadharcIPC.WindowEntry] {
    state.lock.withLock {
      state.scene.windows.filter { !$0.isView && $0.popupOf == nil && mine($0.id) }.map { w in
        RadharcIPC.WindowEntry(id: w.id, title: w.title, app: w.app,
                               area: RadharcIPC.Area(x: Int32(w.content.x), y: Int32(w.content.y),
                                                     width: Int32(w.content.width), height: Int32(w.content.height)),
                               focused: w.id == state.scene.focused, desktop: w.desktop, panel: w.panel)
      }
    }
  }

  func move(id: UInt32, x: Int32, y: Int32) throws(RadharcIPC.WindowError) {
    try change(id) { state.scene.move(id, x: Int(x), y: Int(y)) }
  }

  func resize(id: UInt32, width: UInt32, height: UInt32) throws(RadharcIPC.WindowError) {
    guard width >= 16, height >= 16, width <= 8192, height <= 8192 else { throw .invalid }
    try change(id) { state.scene.resize(id, width: Int(width), height: Int(height)) }
  }

  func top(id: UInt32) throws(RadharcIPC.WindowError) { try change(id) { state.scene.top(id) } }

  func hide(id: UInt32) throws(RadharcIPC.WindowError) { try change(id) { state.scene.hide(id) } }
  func show(id: UInt32) throws(RadharcIPC.WindowError) { try change(id) { state.scene.show(id) } }
  func close(id: UInt32) throws(RadharcIPC.WindowError) { try change(id) { state.scene.requestClose(id) } }
  func zoom(id: UInt32) throws(RadharcIPC.WindowError) { try change(id) { state.scene.zoom(id) } }
  func hidden() -> [UInt32] {
    state.lock.withLock { state.scene.windows.filter { $0.hidden && mine($0.id) }.map { $0.id } }
  }

  // D116's verbs, as `ctl`'s words: the desk's, so `manage`'s.
  func workspaces() -> [RadharcIPC.WorkspaceInfo] { manage ? state.lock.withLock { state.scene.workspaceInfos() } : [] }
  func workspace(_ number: UInt32) throws(RadharcIPC.WindowError) { try verb("workspace \(number)") }
  func send(id: UInt32, to number: UInt32) throws(RadharcIPC.WindowError) { try verb("send \(number) \(id)") }
  func setMode(_ number: UInt32, _ mode: RadharcIPC.WorkspaceMode) throws(RadharcIPC.WindowError) {
    try verb("mode \(mode == .tile ? "tile" : "space") \(number)")
  }
  func act(_ verb: String) throws(RadharcIPC.WindowError) { try self.verb("act " + verb) }
  func verb(_ words: String) throws(RadharcIPC.WindowError) {
    guard manage, state.lock.withLock({ deskVerb(words, state) }) else { throw .invalid }
  }

  /// A verb on window `id`, if it is the client's: its effects (nil: no such window) applied.
  func change(_ id: UInt32, _ verb: () -> [SceneEffect]?) throws(RadharcIPC.WindowError) {
    let done = state.lock.withLock { () -> Bool in
      guard mine(id), let effects = verb() else { return false }
      state.apply(effects)
      state.noteChanges()
      state.wake()
      return true
    }
    guard done else { throw .invalid }
  }
}

/// An input event, routed: the pointer moves the cursor and works the
/// scene; keys go to the focused window; the pointer's events go to the
/// window under it, in its content's coordinates. Under the lock.
func route(_ e: InputEvent, _ state: State) {
  let scene = state.scene
  // The mouse's absolute positions are in the boot framebuffer's pixels:
  // on a display's outputs (D120), the desk's.
  var e = e
  if e.kind == .pointerAbsolute, let from = state.pointerSpace, from.width > 0, from.height > 0 {
    e.x = Int32(Int(e.x) * scene.width / from.width)
    e.y = Int32(Int(e.y) * scene.height / from.height)
  }
  let now = Clock.monotonic()
  state.input(now)
  // The prompt or the lock comes up: every window is told it holds nothing, and hears no release of what it held.
  takeInput(state)
  // The release of a button the window menu heard go down is nobody else's.
  var ofMenu = false
  if e.kind == .buttonUp, let i = state.desk.menuButtons.firstIndex(of: e.code) {
    state.desk.menuButtons.remove(at: i)
    ofMenu = true
  }
  // Control-Alt-Delete (D118): Radharc's alone, always. Unlocked, it
  // locks; locked, it empties the unlock field.
  let both = InputEvent.Modifier.control | InputEvent.Modifier.alt
  if e.kind == .keyDown || e.kind == .keyUp, e.code == 0x4C, e.modifiers & both == both {
    state.keys += 1
    if e.kind == .keyDown, e.flags & InputEvent.isRepeat == 0 {
      state.attentions += 1
      if scene.locked { scene.clearUnlock(now: now) } else { _ = state.lockScreen(now: now) }
    }
    state.wake()
    return
  }
  // Super-Space: Radharc's alone too, whether a question waits or not, so
  // that no program can answer it as the prompt does. It goes to the
  // question on screen, and leaves it again.
  if e.kind == .keyDown || e.kind == .keyUp, e.code == 0x2C {
    let held = state.desk.consumed.contains(e.code)
    let chord = e.kind == .keyDown && e.modifiers & ~InputEvent.Modifier.capsLock == InputEvent.Modifier.superKey
    if held || chord {
      state.keys += 1
      if e.kind == .keyUp { state.desk.released(e) } else if !held {
        state.desk.consumed.append(e.code)
        if !scene.leavePrompt(now: now), let effects = scene.goToPrompt(now: now) { state.apply(effects) }
        takeInput(state)
      }
      state.wake()
      return
    }
  }
  // Locked with no question up: nothing hears anything.
  if scene.locked && scene.prompts.showing == nil {
    switch e.kind {
    case .keyDown, .keyUp:
      state.keys += 1
      state.desk.released(e)
    case .pointerMotion: _ = scene.moveBy(Int(e.ax), Int(e.ay))
    case .pointerAbsolute: _ = scene.moveTo(Int(e.x), Int(e.y))
    default: break
    }
    state.wake()
    return
  }
  // The prompt up: the pointer moves the cursor and works it, and no
  // window hears anything (except a chooser prompt's embedded view).
  if let q = scene.prompts.answering {
    let view = q.view != 0 ? state.window(q.view) : nil
    let chooser = scene.promptLayout?.chooser
    switch e.kind {
    case .keyDown, .keyUp:
      state.keys += 1
      state.desk.released(e)
      if e.code != 0x29, let view { view.deliver(e) }
    case .pointerMotion:
      state.pointer += 1
      _ = scene.moveBy(Int(e.ax), Int(e.ay))
      if let view, let c = chooser {
        var out = e
        out.kind = .pointerAbsolute
        out.x = Int32(scene.pointer.x - c.x)
        out.y = Int32(scene.pointer.y - c.y)
        view.deliver(out)
      }
    case .pointerAbsolute:
      state.pointer += 1
      _ = scene.moveTo(Int(e.x), Int(e.y))
      if let view, let c = chooser {
        var out = e
        out.x = Int32(scene.pointer.x - c.x)
        out.y = Int32(scene.pointer.y - c.y)
        view.deliver(out)
      }
    case .buttonDown, .buttonUp:
      state.pointer += 1
      state.buttons += 1
      if let view, let c = chooser, c.contains(scene.pointer.x, scene.pointer.y) || e.kind == .buttonUp {
        var out = e
        out.x = Int32(scene.pointer.x - c.x)
        out.y = Int32(scene.pointer.y - c.y)
        view.deliver(out)
      }
      if e.code == 1 { state.prompted(scene.promptButton(down: e.kind == .buttonDown, now: Clock.monotonic())) }
    case .wheel:
      state.pointer += 1
      if let view, let c = chooser, c.contains(scene.pointer.x, scene.pointer.y) { view.deliver(e) }
    case .lost:
      break  // Radharc's own marker, never read from a device
    }
    state.wake()
    return
  }
  // The window menu open: it hears everything else.
  if scene.menuOf != 0 || ofMenu {
    if scene.menuOf != 0 { state.menuHears(e) }
    state.wake()
    return
  }
  // A press on a question that waits goes to it, and does nothing else.
  if e.kind == .buttonDown, scene.overNotice, let effects = scene.goToPrompt(now: now) {
    state.pointer += 1
    state.buttons += 1
    state.apply(effects)
    takeInput(state)
    state.wake()
    return
  }
  switch e.kind {
  case .keyDown, .keyUp:
    state.keys += 1
    // Escape puts back a setting on trial, which may have left a screen
    // nobody can read, and goes no further.
    if e.kind == .keyDown, e.code == 0x29, e.flags & InputEvent.isRepeat == 0, state.trial.escape() {
      state.desk.consumed.append(e.code)
      state.desk.ask(.endTrials)
      break
    }
    // Chords first (D116): a holder's chord goes to it and nowhere else.
    if chordTaken(e, state) { break }
    // Escape cancels a drag, and goes no further.
    if scene.drag != nil && e.code == 0x29 {
      if e.kind == .keyDown { state.apply(scene.cancelDrag()) }
      break
    }
    if let ws = state.window(scene.focused) {
      ws.deliver(e)
      if e.kind == .keyDown {
        if ws.keyAt == nil { ws.keyAt = (state.latches, Clock.monotonic()) }
        // A repeat is the press again, not the user's doing in this window: it never counts as input.
        if e.flags & InputEvent.isRepeat == 0 {
          scene.gave(ws.id)
          state.inputReached(ws.id)
        }
      }
    }
  case .pointerMotion:
    state.pointer += 1
    state.apply(scene.moveBy(Int(e.ax), Int(e.ay)))
    if scene.windowsHearPointer { pointerToWindow(e, state) }
  case .pointerAbsolute:
    // The mouse's pixels: the screen is the framebuffer both know.
    state.pointer += 1
    state.apply(scene.moveTo(Int(e.x), Int(e.y)))
    if scene.windowsHearPointer { pointerToWindow(e, state) }
  case .buttonDown, .buttonUp:
    state.pointer += 1
    state.buttons += 1
    // The right button on a window's tab or border: its menu.
    if e.code == 2, e.kind == .buttonDown, let id = scene.menuTarget() {
      state.apply(scene.select())
      if state.openMenu(id, byKey: false) { state.desk.menuButtons.append(e.code) }
      break
    }
    let heard = scene.clientHears(button: e.code, down: e.kind == .buttonDown)
    if e.code == 1 {
      state.apply(scene.button(down: e.kind == .buttonDown, at: e.time != 0 ? e.time : Clock.monotonic()))
    } else if e.kind == .buttonDown {
      state.apply(scene.select())
    }
    if heard { pointerToWindow(e, state) }
  case .wheel:
    state.pointer += 1
    if scene.windowsHearPointer { pointerToWindow(e, state) }
  case .lost:
    break
  }
  state.noteChanges()
  state.wake()
}

/// The prompt, the lock or the window menu has the input, or not: as it takes it, every
/// window is told it holds nothing, and hears no release of what it held.
func takeInput(_ state: State) {
  let taken = state.scene.prompts.active || state.scene.locked || state.scene.menuOf != 0
  if taken && !state.inputTaken { for ws in state.windows { ws.takeAway() } }
  state.inputTaken = taken
}

func pointerToWindow(_ e: InputEvent, _ state: State) {
  guard let t = state.scene.pointerTarget() else { return }
  var out = e
  if e.kind == .pointerMotion || e.kind == .pointerAbsolute || e.kind == .buttonDown || e.kind == .buttonUp {
    out.kind = e.kind == .pointerMotion ? .pointerAbsolute : e.kind
    out.x = Int32(t.x)
    out.y = Int32(t.y)
  }
  guard let ws = state.window(t.window) else { return }
  ws.deliver(out)
  if e.kind == .buttonDown {
    state.scene.gave(ws.id)
    state.inputReached(ws.id)
  }
}

/// The popups for `status` (D200): how many, and a line each, bottom to top: its owner's id and its content's place and
/// size on the screen. A cascaded menu has a popup for each of its levels. Then the menu bar shown at the top of the screen, if
/// one is: `menubar`, its window's id, and its place and size.
func popupsText(_ scene: Scene) -> String {
  scene.followOwners()
  let popups = scene.windows.filter { $0.popupOf != nil && !$0.isBar }
  var out = "popups \(popups.count)\n"
  for p in popups {
    out += "popup \(scene.root(p).id) \(p.content.x) \(p.content.y) \(p.content.width) \(p.content.height)\n"
  }
  for w in scene.windows where w.zoomed && !w.fullscreen { out += "fills \(w.id) \(w.part.rawValue)\n" }
  for bar in scene.windows where bar.isBar && bar.shows {
    out += "menubar \(bar.popupOf ?? 0) \(bar.content.x) \(bar.content.y) \(bar.content.width) \(bar.content.height)\n"
  }
  return out
}

/// The mailbox windows for `status` (D184): how many, the presents they had replaced, and a line each, its presents
/// taken and replaced. Under the state's lock.
func mailboxStatus(_ state: State) -> String {
  let mailbox = state.windows.filter { $0.presents.mode == .mailbox }
  var out = "mailbox windows \(mailbox.count) replaced \(state.replacedPresents)\n"
  for ws in mailbox { out += "mailbox \(ws.id) presents \(ws.presents.taken) replaced \(ws.presents.replaced)\n" }
  return out
}

/// Where a frame's time went, from the latch thread's wake to the frame made, in ns.
struct FrameParts {
  var whole: Int64 = 0
  /// The state's lock waited for; the presents taken; the frames, the clocks and a GPU opened late.
  var lock: Int64 = 0, presents: Int64 = 0, prepared: Int64 = 0
  /// On the GPU: the uploads and the list, the GPU's work, and its frame read back by the CPU. Then the copy to the screen.
  var build: Int64 = 0, gpu: Int64 = 0, read: Int64 = 0, copied: Int64 = 0

  var text: String {
    "\(whole / 1000) us: lock \(lock / 1000) presents \(presents / 1000) prepare \(prepared / 1000) build \(build / 1000) "
      + "gpu \(gpu / 1000) read \(read / 1000) copy \(copied / 1000)"
  }
}

/// The latch's timing for `status`: medians and maxima of recent frames.
func timing(_ state: State, _ admission: String) -> String {
  func stat(_ v: [Int64]) -> String {
    guard !v.isEmpty else { return "-" }
    let s = v.sorted()
    return "median \(s[s.count / 2] / 1000) us max \(s[s.count - 1] / 1000) us"
  }
  var slow: FrameParts?
  for p in state.frameParts where p.whole > slow?.whole ?? -1 { slow = p }
  let slowest = slow?.text ?? "-"
  return "vblank \(state.clock.locked ? "display" : "synthetic") \(state.period) ns\nlatch \(admission)\nlatches \(state.latches)\n"
    + "late \(stat(state.lateness))\nshown \(stat(state.shownAfter))\nslowest \(slowest)\n"
}

/// The most samples one read of `pixel`'s area gives (seven bytes each, so a read fits one of Node's).
let pixelSamples = 4096
/// The frames whose damage `pixel` keeps, to say since when an area is unchanged.
let damageKept = 64

/// `pixel`'s area, under the lock: `frame N settled` or `frame N pending` (a change or a present not yet on the screen), then a line for
/// each row of samples, six hex digits each. All from the frame shown now, the one `status` counts as `frames N`; black where the
/// shadow's rules hide a pixel.
func areaText(_ state: State, _ p: (x: Int, y: Int, width: Int, height: Int, cols: Int, rows: Int)) -> String {
  let pending = !state.scene.damage.isEmpty || state.windows.contains { !$0.presents.queue.isEmpty }
  let digits = Array("0123456789abcdef".utf8)
  // The frame from which the area has been as it is now: the last whose damage touched it, or, past the damage kept, the oldest kept.
  let area = Radharc.Rect(x: p.x, y: p.y, width: p.width, height: p.height)
  var since = state.damaged.count == damageKept ? state.damaged[0].frame : 0
  for d in state.damaged where !d.rect.intersection(area).isEmpty { since = d.frame }
  var out = Array("frame \(state.frames) \(pending ? "pending" : "settled") since \(since)\n".utf8)
  out.reserveCapacity(out.count + p.cols * p.rows * 6 + p.rows)
  for r in 0..<p.rows {
    let y = p.y + (p.height - 1) * r / max(p.rows - 1, 1)
    for c in 0..<p.cols {
      let x = p.x + (p.width - 1) * c / max(p.cols - 1, 1)
      let hidden = state.shadowSecurity.hidesPixel(x, y, locked: state.scene.locked, panel: state.scene.promptLayout?.panel)
      let v = hidden ? 0 : state.framebuffer.shown(x: x, y: y) ?? 0
      for shift in stride(from: 20, through: 0, by: -4) { out.append(digits[Int((v >> UInt32(shift)) & 0xF)]) }
    }
    out.append(0x0A)
  }
  return String(decoding: out, as: UTF8.self)
}

func hexColor(_ p: UInt32) -> String {
  let digits = Array("0123456789abcdef".utf8)
  var out: [UInt8] = []
  for shift in stride(from: 20, through: 0, by: -4) { out.append(digits[Int((p >> UInt32(shift)) & 0xF)]) }
  return String(decoding: out, as: UTF8.self)
}

/// Reads `path` for good on a thread of its own, giving each read's bytes
/// to `body` under the state's lock: /dev/kbd's and /dev/mouse's readers.
func reading(_ ns: Namespace, _ path: String, _ state: State, _ body: @escaping @Sendable ([UInt8]) -> Void) -> Bool {
  guard var file = try? ns.open(path) else { return false }
  let raw = file.takeChannel().release()
  do throws(Status) {
    _ = try Thread.spawn {
      var file = NodeIPC.NodeClient(channel: Handle(raw: raw))
      var backoff = Backoff()
      while true {
        while let bytes = try? file.read(offset: 0, max: 256), !bytes.isEmpty {
          backoff.reset()
          state.lock.withLock { body(bytes) }
        }
        print("radharc: \(path) ended")
        // The service behind it may restart: opened again, after waits that grow while it isn't there.
        while true {
          sleep(until: Clock.monotonic() + backoff.next())
          if var opened = try? ns.open(path) {
            file = NodeIPC.NodeClient(channel: Handle(raw: opened.takeChannel().release()))
            break
          }
        }
        print("radharc: \(path) opened again")
      }
    }.release()
  } catch {
    return false
  }
  return true
}

/// A theme file is read whole into memory, so one larger isn't read.
let mostThemeBytes: UInt64 = 256 * 1024

/// The themes installed: the image's (`/lib/theme`), and the user's on the
/// volume (`Settings.themes`), each a file, or a package's directory with
/// its file as `theme`. One of the user's with a shipped name is the one
/// used (D133).
func installedThemes(_ ns: Namespace) -> [(name: String, text: [UInt8])] {
  var out: [(name: String, text: [UInt8])] = []
  for dir in ["/lib/theme", Settings.themes] {
    guard let entries = try? ns.list(dir) else { continue }
    for e in entries where ThemeFile.isName(e.name) {
      let path = dir + "/" + e.name + (e.qid.kind == .directory ? "/theme" : "")
      guard var f = try? ns.open(path), let s = try? f.stat(), s.size <= mostThemeBytes, let text = try? f.readAll()
      else {
        print("radharc: theme: can't read \(path)")
        continue
      }
      out.removeAll { same($0.name, e.name) }
      out.append((e.name, text))
    }
  }
  return out
}

/// A reader of `theme/events`: the lines it hasn't read yet.
final class ThemeReader: @unchecked Sendable {
  var bytes: [UInt8] = []
}

/// The theme tree (theming.md §3): one, mounted at `theme` in every
/// client's tree. `active` (the theme in force), `themes/` (each installed
/// theme's file), `ctl` (ThemeControl's commands; a read gives why the last
/// one was refused), `events` (a line a change, each reader its own) and
/// `resolved` (the theme in force as one wire message, memory to map). A
/// change redraws the decorations.
@safe final class ThemeTree: @unchecked Sendable {
  let lock = Lock()
  let publishLock = Lock()
  var control: ThemeControl
  /// The tree of a client granted `windows manage`: with `ctl`.
  let tree: NodeTree
  /// The tree of every other client: all but `ctl`, which changes the theme for the whole desk.
  let readOnly: NodeTree
  /// Serves both trees, and makes a connection for a client to one of them.
  let dispatcher: IPCDispatcher
  let state: State
  var readers: [ThemeReader] = []
  var events: TreeNode? = nil
  var resolved: TreeNode? = nil
  var readOnlyEvents: TreeNode? = nil
  var readOnlyResolved: TreeNode? = nil

  /// The themes it can load now, under a lock of their own (`installed` is
  /// asked under any lock), and their files' nodes in both trees.
  let names: Locked<[String]>
  var files: [(NodeTree, TreeNode)] = []
  /// One reading of the themes at a time. (Outermost, before `publishLock`.)
  let readLock = Lock()
  let ns: Namespace
  /// The faces that come with the theme in force; `publishLock`'s.
  let faces: ThemeFaces

  init(state: State, dispatcher: IPCDispatcher, control: ThemeControl, ns: Namespace) {
    self.ns = ns
    self.state = state
    self.dispatcher = dispatcher
    self.control = control
    names = Locked(control.names)
    tree = NodeTree(dispatcher: dispatcher)
    readOnly = NodeTree(dispatcher: dispatcher)
    faces = ThemeFaces(trees: [tree, readOnly])
    events = fill(tree)
    readOnlyEvents = fill(readOnly)
    tree.text("ctl", read: { self.lock.withLock { self.control.refusal.map { $0 + "\n" } ?? "" } },
              write: { (text: String) throws(NodeError) in try self.command(text) })
    showInstalled()
    publish()
  }

  /// `themes/` as installed now.
  func showInstalled() {
    let now = lock.withLock { control.installed }
    for (t, n) in files { t.remove(n) }
    files = []
    for t in now {
      files.append((tree, tree.file("themes/" + t.name, t.text)))
      files.append((readOnly, readOnly.file("themes/" + t.name, t.text)))
    }
    let known = ["base"] + now.map { $0.name }
    names.withLock { $0 = known }
  }

  /// The themes in `/lib/theme` and on the volume read again: listed, and
  /// the one in force drawn anew if it changed. Off the state's lock.
  func reread() {
    readLock.lock()
    defer { readLock.unlock() }
    let now = installedThemes(ns)
    let (listed, changed, refusal) = lock.withLock { () -> (Bool, Bool, String?) in
      let before = control.installed
      let changed = control.install(now)
      let listed = before.count != now.count || !zip(before, now).allSatisfy { same($0.name, $1.name) && $0.text == $1.text }
      return (listed, changed, listed ? control.refusal : nil)
    }
    if listed { showInstalled() }
    if let refusal { print("radharc: theme: \(refusal)") }
    if changed {
      publish()
    } else if refreshFaces() {
      // The same theme, in other faces.
      lock.withLock { control.renew() }
      publish()
    }
  }

  /// The faces of the theme in force looked for again; whether they are
  /// others now.
  func refreshFaces() -> Bool {
    publishLock.lock()
    defer { publishLock.unlock() }
    return lookForFaces()
  }

  /// The same, under `publishLock`.
  func lookForFaces() -> Bool {
    let (theme, chain, contrast) = lock.withLock { (control.theme, control.chain, control.highContrast) }
    return faces.refresh(theme, chain: chain, highContrast: contrast, ns)
  }

  /// A tree's nodes but `ctl`; its `events` node.
  func fill(_ tree: NodeTree) -> TreeNode? {
    tree.text("active", read: { self.lock.withLock { self.control.active } })
    return tree.stream("events", NodeStream(perChannel: {
      let reader = ThemeReader()
      self.lock.withLock { self.readers.append(reader) }
      return NodeStreamChannel(take: { max in
        self.lock.withLock { () -> [UInt8]? in
          guard !reader.bytes.isEmpty else { return nil }
          let n = min(max, reader.bytes.count)
          defer { reader.bytes.removeFirst(n) }
          return Array(reader.bytes[..<n])
        }
      }, closed: { self.lock.withLock { self.readers.removeAll { $0 === reader } } })
    }))
  }

  /// A ctl write: the theme changes, or the write fails and its readers
  /// hear why.
  /// Whether `name` is a theme it can load (any thread, any lock).
  func installed(_ name: String) -> Bool { names.withLock { $0.contains { same($0, name) } } }

  /// The theme Settings held at `readAt` (D119): in force if it changed.
  /// A `ctl` write since then is newer, and stays: `command` changes the
  /// theme and asks for its write under the same lock.
  func settle(readAt: Int, theme: String, highContrast: Bool, knobs: [(name: String, value: String)]) {
    let changed = lock.withLock { () -> Bool in
      let writes = state.lock.withLock { state.desk.writes }
      do throws(ThemeCommandError) {
        if let changed = try control.settle(readAt: readAt, writes: writes, theme: theme, highContrast: highContrast, knobs: knobs) {
          return changed
        }
      } catch {
        print("radharc: theme: \(error.reason)")
        return false
      }
      // Too old to apply. A write still pending has an event of its own to come; one that has finished may not.
      if !writes.holds(ThemeControl.areas) { state.lock.withLock { state.desk.ask(.theme) } }
      return false
    }
    if changed { publish() }
  }

  func command(_ text: String) throws(NodeError) {
    // A theme copied in a moment ago can be loaded.
    if text.utf8.starts(with: "load ".utf8) { reread() }
    let refused = lock.withLock { () -> String? in
      do throws(ThemeCommandError) {
        _ = try control.command(text)
        // What it set is kept as Settings' (D119): the theme, high
        // contrast, the accent.
        let w = text.utf8.split(whereSeparator: { $0 == 0x20 || $0 == 0x0A }).map { String(decoding: $0, as: UTF8.self) }
        var keep: (String, SettingValue)?
        if w.count == 2, same(w[0], "load") {
          keep = (Settings.theme.name, .string(w[1]))
        } else if w.count == 2, same(w[0], "contrast") {
          keep = (Settings.highContrast.name, .bool(same(w[1], "on")))
        } else if w.count == 3, same(w[0], "knob"), same(w[1], "accent") {
          let v = w[2].utf8.starts(with: "accent.".utf8) ? String(decoding: w[2].utf8.dropFirst(7), as: UTF8.self) : "theme"
          keep = (Settings.accent.name, .string(v))
        }
        if let keep { state.lock.withLock { state.desk.ask(.store(area: "Appearance", name: keep.0, value: keep.1)) } }
        return nil
      } catch {
        tell("refused \(error.reason)\n")
        return error.reason
      }
    }
    guard refused == nil else {
      print("radharc: theme: \(refused!)")
      throw .invalid
    }
    publish()
  }

  /// To every reader of `events` (under the lock).
  func tell(_ line: String) {
    for r in readers { r.bytes += Array(line.utf8) }
    if let events { tree.ready(events) }
    if let readOnlyEvents { readOnly.ready(readOnlyEvents) }
  }

  /// The theme in force out: `resolved`, the decorations, and a line to
  /// `events`.
  func publish() {
    // One at a time, from the snapshot to `setTheme`: a ctl write and Settings' change both publish, from threads of
    // their own, and the older theme must not be the last written. (Outermost: nothing else takes it.)
    publishLock.lock()
    defer { publishLock.unlock() }
    // Its faces first: a program that hears of the theme looks for them.
    _ = lookForFaces()
    let (theme, wire, line) = lock.withLock { () -> (Theme, [UInt8]?, String) in
      let c = control
      let line = "theme \(c.name) variant \(c.variant ?? "none") generation \(c.generation)"
      return (c.theme, RadharcIPC.ResolvedTheme(c.theme, generation: c.generation).encoded(), line)
    }
    if let wire {
      do throws(Status) {
        for (t, isFull) in [(tree, true), (readOnly, false)] {
          let memory = try Memory.create(pages: UInt64((wire.count + 4095) / 4096))
          let m = try Mapping(memory, length: UInt64(wire.count))
          m.write(wire, at: 0)
          if let node = isFull ? resolved : readOnlyResolved {
            t.setMemory(node, memory, size: UInt64(wire.count))
          } else {
            let node = t.memory("resolved", memory, size: UInt64(wire.count), executable: false)
            if isFull { resolved = node } else { readOnlyResolved = node }
          }
        }
      } catch {
        print("radharc: theme: can't keep the resolved theme: \(error.rawValue)")
      }
    } else {
      print("radharc: theme: the resolved theme is larger than a message")
    }
    // Told only now: whoever hears of it maps `resolved` at once.
    let generation = lock.withLock { () -> UInt64 in
      tell(line + "\n")
      return control.generation
    }
    let own = faces.fonts
    state.lock.withLock { state.setTheme(theme, generation: generation, own: own) }
    state.wake()
    print("radharc: \(line)")
  }
}

/// Windows' frames drawn off the latch thread: a thread of its own with
/// the painter, which keeps its glyphs and their places together, taking
/// the windows' asks in turn. A new theme's painter drops what was asked.
final class FrameDrawer: @unchecked Sendable {
  /// A window's frame for a title and focus, or its clock's face for a
  /// time and an area's size (D114).
  enum Job {
    case frame(window: UInt32, title: String, focused: Bool, zoomable: Bool, scale: Int)
    case clock(window: UInt32, text: String, width: Int, height: Int, scale: Int)
    /// The window menu opens, with the keys it prints; and what it hears.
    case menu(WindowMenuFacts, keys: [(line: String, text: String)])
    case menuHears(UInt64, WindowMenuInput)
  }
  let lock = Lock()
  var painter: Painter?
  var jobs = DrawJobs<Job>()
  let bell: Counter
  var rung: Int64 = 0

  init?(_ state: State) {
    guard let c = try? Counter.create() else { return nil }
    bell = c
    _ = try? Thread.spawn { [self] in
      var seen: Int64 = 0
      // The menu open, or the last that was.
      var menu: WindowMenu?
      while true {
        let next = lock.withLock { () -> (Int, Job, Painter)? in
          guard let p = painter, let (g, job) = jobs.next() else { return nil }
          return (g, job, p)
        }
        guard let (g, job, p) = next else {
          _ = try? bell.wait(until: seen + 1)
          seen = bell.read()
          continue
        }
        var painter = p
        switch job {
        case .frame(let window, let title, let focused, let zoomable, let scale):
          let t = FrameTemplate(&painter, title: title, focused: focused, zoomable: zoomable, scale: scale)
          keep(g, painter)
          // A theme is put in force under the state's lock (`setTheme`), so none is between the question and the answer.
          state.lock.withLock { if wants(g) { state.drawn(t, window: window) } }
        case .clock(let window, let text, let width, let height, let scale):
          let f = ClockFace(&painter, text: text, width: width, height: height, scale: scale)
          keep(g, painter)
          state.lock.withLock { if wants(g) { state.drawn(f, window: window) } }
        case .menu(let facts, let keys):
          var m = WindowMenu(facts, keys: keys, painter: painter)
          let levels = m.levels() ?? []
          keep(g, m.painter)
          state.lock.withLock { if wants(g) { state.drawn(levels, menu: facts.serial) } }
          menu = m
        case .menuHears(let serial, let input):
          guard menu?.facts.serial == serial, menu?.isOpen == true else { continue }
          menu?.take(input)
          if menu?.isOpen == true {
            guard let levels = menu?.levels() else { continue }
            state.lock.withLock { if wants(g) { state.drawn(levels, menu: serial) } }
          } else {
            let line = menu?.chosen
            menu = nil
            state.lock.withLock { state.menuLeft(serial, line) }
          }
        }
      }
    }.release()
  }

  /// Its glyphs kept for the next, unless the theme changed meanwhile.
  func keep(_ g: Int, _ p: Painter) {
    lock.withLock { if jobs.wants(g) { painter = p } }
  }

  /// Whether what was drawn for `g` is in the theme in force (under the
  /// state's lock).
  func wants(_ g: Int) -> Bool { lock.withLock { jobs.wants(g) } }

  /// The theme's painter from now on; what was asked before is dropped.
  func use(_ p: Painter) {
    lock.withLock {
      painter = p
      jobs.themeChanged()
    }
    ring()
  }

  func ask(window: UInt32, title: String, focused: Bool, zoomable: Bool, scale: Int) {
    lock.withLock { jobs.ask(.frame(window: window, title: title, focused: focused, zoomable: zoomable, scale: scale)) }
    ring()
  }

  func ask(menu facts: WindowMenuFacts, keys: [(line: String, text: String)]) {
    lock.withLock { jobs.ask(.menu(facts, keys: keys)) }
    ring()
  }

  func ask(menu serial: UInt64, hears input: WindowMenuInput) {
    lock.withLock { jobs.ask(.menuHears(serial, input)) }
    ring()
  }

  func ask(clock window: UInt32, text: String, width: Int, height: Int, scale: Int) {
    lock.withLock { jobs.ask(.clock(window: window, text: text, width: width, height: height, scale: scale)) }
    ring()
  }

  func ring() {
    try? bell.add(1)
  }
}

/// The faces in /lib/fonts (a directory a family, a file a face), mapped.
func faces(_ ns: Namespace) -> [OpenType.Font] {
  guard let families = try? ns.list("/lib/fonts") else { return [] }
  var out: [OpenType.Font] = []
  for family in families {
    let dir = "/lib/fonts/" + family.name
    // (Bytes compared: tier 0 has no Unicode tables.)
    for face in (try? ns.list(dir)) ?? [] where isFaceName(face.name) {
      if let m = try? ns.memory(dir + "/" + face.name, executable: false), let font = mappedFace(m.vmo, size: Int(m.size)) {
        out.append(font)
      }
    }
  }
  return out
}

/// Whether devmgr is still binding drivers (its status hasn't said
/// `bound N unanswered 0` yet): a display may still come.
func devmgrBinding(_ ns: Namespace) -> Bool {
  guard var f = try? ns.open("/svc/devmgr/status"), let text = try? f.readAll() else { return false }
  return !text.split(separator: 0x0A).contains {
    $0.starts(with: Array("bound ".utf8)) && $0.reversed().starts(with: " unanswered 0".utf8.reversed())
  }
}

/// Let go of with the console's connection: the console has ended.
final class ConsoleEnd {
  let handover: ConsoleHandover
  init(_ handover: ConsoleHandover) { self.handover = handover }
  deinit { try? handover.ended.add(1) }
}

/// Takes the screen from the console (console(4)): before the first frame,
/// and again from each console that starts after one has ended, which would
/// draw over the desk otherwise.
final class ConsoleHandover: @unchecked Sendable {
  let ns: Namespace
  let dispatcher: IPCDispatcher
  let state: State
  /// Consoles that gave the screen up, and connections of theirs that ended.
  let taken: Counter
  let ended: Counter

  init(ns: Namespace, dispatcher: IPCDispatcher, state: State) throws(Status) {
    self.ns = ns
    self.dispatcher = dispatcher
    self.state = state
    taken = try Counter.create()
    ended = try Counter.create()
  }

  /// Whether a console gave the screen up, within two seconds.
  func start() -> Bool {
    guard let handoff = try? ns.connect("/svc/console/handoff") else { return false }
    let first = handoff.release()
    guard let thread = try? Thread.spawn({ [self] in follow(first) }) else {
      _ = Handle(raw: first)
      return false
    }
    _ = thread.release()
    _ = try? taken.wait(until: 1, deadline: Clock.monotonic() + 2_000_000_000)
    return taken.read() > 0
  }

  func take(_ handoff: consuming Handle) -> Bool {
    guard let ends = try? dispatcher.pair() else { return false }
    let session = CompositorSession(state: state, end: ConsoleEnd(self), client: "console")
    guard (try? dispatcher.add(RadharcIPC.CompositorServer(channel: ends.b, impl: session))) != nil else { return false }
    var client = RadharcIPC.HandoffClient(channel: handoff)
    guard (try? client.take(compositor: ends.a)) != nil else { return false }
    try? taken.add(1)
    return true
  }

  func follow(_ first: UInt64) {
    _ = take(Handle(raw: first))
    while true {
      let ends = ended.read()
      _ = try? ended.wait(until: ends + 1)
      // The launcher starts it again (its manifest's `restart`), or leaves it failed.
      for _ in 0..<60 {
        sleep(until: Clock.monotonic() + 500_000_000)
        if let next = try? ns.connect("/svc/console/handoff"), take(next) {
          state.lock.withLock { state.scene.damageAll() }
          state.wake()
          break
        }
      }
    }
  }
}

@main struct RadharcService {
  static func main() {
    let start = Startup.current
    let ns: Namespace
    do throws(NamespaceError) { ns = try Namespace(start) } catch { Process.fail("no namespace") }
    let dispatcher: IPCDispatcher
    let work: Counter, bell: Counter, volumeBell: Counter, volumeOpened: Counter
    do throws(Status) {
      dispatcher = try IPCDispatcher()
      work = try Counter.create()
      bell = try Counter.create()
      volumeBell = try Counter.create()
      volumeOpened = try Counter.create()
    } catch { Process.fail("can't make a dispatcher") }

    // The boot framebuffer, devmgr's (devmgr(8)): what it is, and a window over its pages.
    guard let info = ns.readText("/dev/framebuffer/info"), let boot = Framebuffer(described: info),
      let pages = try? ns.memory("/dev/framebuffer/window", executable: false)
    else { Process.fail("no boot framebuffer at /dev/framebuffer") }
    let fb = (width: Int(boot.width), height: Int(boot.height), stride: Int(boot.stride))
    let first: UInt64
    do throws(Status) { first = try Framebuffer.map(boot, pages.vmo) } catch {
      Process.fail("can't map the framebuffer: \(error.rawValue)")
    }
    // A display driver's outputs (D120), once devmgr has bound one: it
    // binds as it goes, so a few seconds are given it; else the boot
    // framebuffer.
    var sink: DisplaySink?
    var displayName = "display0"
    if (try? ns.list("/dev")) != nil {
      let until = Clock.monotonic() + 5_000_000_000
      while sink == nil && Clock.monotonic() < until {
        if let found = DisplaySink.first(ns) {
          sink = found.sink
          displayName = found.name
        } else {
          guard devmgrBinding(ns) else { break }
          sleep(until: Clock.monotonic() + 100_000_000)
        }
      }
    }
    let out = unsafe FramebufferOut(UnsafeMutableRawPointer(bitPattern: UInt(first))!, stride: fb.stride, swap: !boot.bgr,
                                    display: sink)
    let state = State(width: sink?.width ?? fb.width, height: sink?.height ?? fb.height, framebuffer: out,
                      dispatcher: dispatcher, work: work, bell: bell, volumeBell: volumeBell, volumeOpened: volumeOpened)
    if let sink {
      state.pointerSpace = (fb.width, fb.height)
    }
    // A GPU composes (D121; Venus's or a native driver's), on a display driver's outputs or the boot framebuffer; else the CPU.
    state.gpuNamespace = ns
    state.gpu = state.makeGPU(width: state.scene.width, height: state.scene.height)
    if let g = state.gpu { state.sayRenderer(g) } else { state.gpuLate = (ns, 0, Clock.monotonic() + 500_000_000) }
    state.lock.withLock {
      state.refreshOutputs()
      state.clock.mode(refresh: sink?.refresh ?? 0, now: Clock.monotonic())
    }
    // The faces windows' titles are drawn in (its manifest's /lib/fonts).
    state.faces = faces(ns)
    print("radharc: \(state.faces.count) faces for the windows' frames")
    let display = sink.map { "\(displayName) outputs \($0.summary)" }
      ?? "framebuffer \(fb.width)x\(fb.height) stride \(fb.stride) \(boot.bgr ? "bgr888x" : "rgbx888")"

    // Only now, with the renderer made for the desk's size and the faces
    // loaded: a change of the outputs resizes the desk, and following them
    // may set a mode at once.
    if let sink { followOutputs(ns, "/dev/\(displayName)/display", sink, state) }

    // The console gives up the screen before anything is drawn on it, a locked volume's question too, and moves into a
    // window once this serves.
    let handedOver = (try? ConsoleHandover(ns: ns, dispatcher: dispatcher, state: state))?.start() ?? false

    // The latch thread: at the vblank after each change.
    let latchThread: Handle
    do throws(Status) {
      latchThread = try Thread.spawn {
        var seen: Int64 = 0  // the work counter's value last looked at
        var latched: Int64 = 0  // the last vblank latched
        while true {
          // Until there's work, or a throttled present comes due.
          let now = Clock.monotonic()
          let due = state.lock.withLock { () -> Int64? in
            state.tick(now)
            return state.due(at: state.clock.at(state.clock.after(now) + 1))
          }
          if due != 0 {
            _ = try? state.work.wait(until: seen + 1, deadline: due ?? 0)
            seen = state.work.read()
            let again = state.lock.withLock { () -> Int64? in
              let woke = Clock.monotonic()
              state.tick(woke)
              return state.due(at: woke + state.period)
            }
            if again != 0 { continue }
          } else {
            seen = state.work.read()
          }
          // The next vblank that can still be made and isn't latched yet,
          // latched its lead before.
          let vblank = state.lock.withLock { () -> Int64 in
            var n = max(state.clock.after(Clock.monotonic() + state.latchLead), latched + 1)
            if Clock.monotonic() > state.clock.at(n) - state.latchLead { n += 1 }
            latched = n
            return state.clock.at(n)
          }
          sleep(until: vblank - state.latchLead)
          let woke = Clock.monotonic()
          state.lock.withLock { state.latch(vblank: vblank, now: woke) }
          state.showDirect()
          state.followDisplay()
        }
      }
    } catch {
      Process.fail("can't start the latch thread")
    }
    // It runs at the program's priority (its manifest's `priority`): no deadline is asked for it.
    let admitted = "no deadline"
    // The mouse service keeps the pointer inside this screen; its positions come back in the same pixels.
    _ = ns.writeText("/dev/mousectl", "screen \(fb.width) \(fb.height)")

    // Input: kbdfs's keys and the mouse's pointer, routed.
    guard let kit = try? KeyboardKit() else { Process.fail("can't make the keyboard's repeat") }
    state.kit = kit
    let keyboard = kit.decoder
    let haveKeys = reading(ns, "/dev/kbd", state) { bytes in
      // A key at a time, so that what Control-Alt-Delete empties is what was typed before it, and not after; and so that what
      // was typed before the prompt had the keys isn't for it, nor is Super-Space's space.
      for press in KeyboardDecoder.presses(bytes) {
        let (events, held) = keyboard.withLock { ($0.decode(press, time: Clock.monotonic()), $0.held) }
        let had = state.scene.prompts.active
        for e in events {
          // The window that gets the key: none while a prompt, the lock or the window menu has the keys.
          let target = !state.scene.prompts.active && !state.scene.locked && state.scene.menuOf == 0 ? state.scene.focused : 0
          route(e, state)
          kit.noted(e, window: target)
        }
        for rune in KeyboardDecoder.typed(press) where had && !(rune == 0x20 && held.contains(KeyRune.mod4)) {
          state.prompted(state.scene.promptTyped(rune, now: Clock.monotonic()))
          state.wake()
        }
      }
    }
    let mouse = Locked(MouseDecoder())
    let havePointer = reading(ns, "/dev/mouse", state) { bytes in
      let events = mouse.withLock { $0.decode(bytes) }
      for e in events { route(e, state) }
    }
    if !haveKeys { print("radharc: no /dev/kbd: no keys") }
    if !havePointer { print("radharc: no /dev/mouse: no pointer") }
    let inputs = (haveKeys ? "keys /dev/kbd" : "no keys") + ", " + (havePointer ? "pointer /dev/mouse" : "no pointer")

    // The settings are read next: an encrypted volume's passphrase is asked for first (Unlock.swift).
    do throws(Status) {
      _ = try Thread.spawn { VolumeUnlock.run(state, ns) }.release()
      try state.volumeOpened.wait(until: 1)
    } catch { Process.fail("can't watch the volume: \(error.rawValue)") }

    // The themes installed, Platinum Indigo in force.
    let control = ThemeControl(preferred: "platinum-indigo", installed: installedThemes(ns))
    if let why = control.refusal { print("radharc: theme: \(why)") }
    // Its own dispatcher and thread: each client's tree forwards to it as a
    // mount, waiting for its answer.
    let themes: ThemeTree
    do throws(Status) {
      let own = try IPCDispatcher()
      themes = ThemeTree(state: state, dispatcher: own, control: control, ns: ns)
      _ = try Thread.spawn {
        own.run()
        print("radharc: the theme tree stopped")
      }.release()
    } catch {
      Process.fail("can't serve the theme tree: \(error.rawValue)")
    }


    // Workspaces as kept (D116), and the worker that calls layouts and
    // writes Settings; the Grants that let `shortcuts` in, followed.
    state.desk.ns = ns
    state.lock.withLock {
      restoreWorkspaces(state, ns)
    }
    state.openVolume(Settings.read("Lock", ns))
    settleScale(state, ns)
    settleMenuBar(state, ns)
    noteTrials(state, ns)
    state.desk.themes = themes
    state.lock.withLock {
      state.desk.themedSpace = state.scene.current
      state.desk.ask(.theme)
    }
    _ = try? Thread.spawn { runDesk(state, ns) }.release()
    // The keyboard: Settings' repeat and layout, now and as they change.
    kit.apply(state, ns)
    _ = try? Thread.spawn { runRepeat(state, kit) }.release()
    _ = try? Thread.spawn { followGrants(state, ns, kit) }.release()
    _ = try? Thread.spawn { if let w = Settings.watchThemes(ns) { followThemes(state, w) } }.release()
    _ = try? Thread.spawn { if let w = Settings.watchFonts(ns) { followThemes(state, w) } }.release()
    // `prompt`, in the tree of a client granted it: each open asks one
    // question, which a read then waits to hear answered.
    func promptFile(_ tree: NodeTree, client: String, unlocks: Bool) {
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
    // its windows marked as its own.
    func populate(_ tree: NodeTree, client: String, grants: [String]) {
      func granted(_ g: String) -> Bool { grants.contains { same($0, g) } }
      let prompt = granted("prompt"), chooser = granted("chooser")
      // `manage`: the windows of every client are seen and worked on, and the desk's verbs and theme are the client's;
      // `shell`: it may take the desktop's or a panel's role; `capture`: it reads the screen's pixels (`pixel`) as well.
      let manage = granted("manage"), shell = granted("shell"), capture = granted("capture")
      tree.text("status", read: {
        // The theme in force, under the theme tree's own lock, not the state's.
        let theme = themes.lock.withLock { "theme \(themes.control.name) variant \(themes.control.variant ?? "none")\n" }
        return theme + state.lock.withLock {
          "screen \(state.scene.width)x\(state.scene.height)\ndisplay "
            + (state.framebuffer.display.map { "\(displayName) outputs \($0.summary), resizes \($0.resizes)" } ?? display)
            + "\n" + state.scaleStatus()
            + trialStatus(state)
            + "input \(inputs)\n"
            + timing(state, admitted)
            + "windows \(state.windows.count)\n" + popupsText(state.scene)
            + "focused \(state.scene.focused)\nframes \(state.frames)\n"
            + "pointer \(state.scene.pointer.x) \(state.scene.pointer.y)\nkeys \(state.keys) pointer events \(state.pointer) buttons \(state.buttons)\n"
            + (state.kit?.summary ?? "")
            + state.inputLosses
            + "prompts \(state.scene.prompts.queue.count) asked \(state.asked) ignored \(state.scene.prompts.ignored) "
            + (state.scene.prompts.showing == nil ? "none\n" : state.scene.prompts.active ? "active\n" : "waiting\n")
            + "clip commits \(state.clip.commits) refused \(state.clipRefused) fed \(state.clipFeed.fed)\n"
            + "drags \(state.drags) drops \(state.drops)\n"
            + "clocks \(state.scene.windows.filter { $0.clock != nil }.count) frames \(state.clockFrames)\n"
            + "meters \(state.windows.filter { $0.meterOn }.count)\n"
            + (state.idle ? "idle\n" : "active\n")
            + "mappings \(Memory.mappings) windows \(state.windows.count) images \(state.windows.reduce(0) { $0 + $1.images.count })\n"
            + "workspace \(state.scene.current) of \(state.scene.spaces.count)\n"
            + "layouts \(state.desk.layouts.isEmpty ? "-" : state.desk.layouts.joined(separator: " "))"
            + " refused \(state.desk.refused) failed \(state.desk.failed) replaced \(state.desk.replaced)\n"
            + "missed \(state.missedFrames) frames\n"
            + "switch \(state.desk.switchFrames) frames switches \(state.desk.switches)\n"
            + "shortcuts \(state.desk.holders.count) chords \(state.desk.chords.count) pressed \(state.desk.chordsPressed)\n"
            + "capture \(state.desk.captors.count) holders frames \(state.captured)\n"
            + "volume \(state.volumeLocked ? "locked" : "open")\n"
            + "lock \(state.scene.locked ? "locked" : "unlocked") ready \(state.lockChannels.filter { $0.ready }.count)"
            + " locks \(state.locks) unlocks \(state.unlocks) attentions \(state.attentions)\n"
            + "theme switch \(state.themeSwitchFrames) frames switches \(state.themeSwitches)\n"
            + "key draw \(state.keyDraw.last / 1000) us most \(state.keyDraw.most / 1000) us shown \(state.keyDraw.frames) frames"
            + " most \(state.keyDraw.mostFrames) timed \(state.keyDraw.timed)\n"
            + mailboxStatus(state)
            + (state.firstShown.map { "first frame at \($0.at) \($0.title)\n" } ?? "")
            + (state.gpu.map { "renderer gpu frames \($0.frames) last \($0.lastFrame / 1000) us on \($0.backend)\(state.directOn ? " scanout direct" : "")\nimages imported \($0.imported) uploaded \($0.uploaded)\n" } ?? state.cpuLine)
            + (state.gpu.map { g in
              let t = g.composeTimes
              return "renderer compose median \(t.median / 1000) us most \(t.most / 1000) us of \(t.count) frames, queue priority \(g.priorityName)"
                + (g.priorityRefusal.map { " (refused: \($0))" } ?? "") + "\n"
            } ?? "")
        }
      })
      // D114: whether someone is at the desktop, and the pacing, each read
      // when it changes.
      let idle = tree.changing("idle", { state.lock.withLock { state.idle ? "idle\n" : "active\n" } })
      let pacing = tree.changing("pacing", { state.lock.withLock { "p99 \(state.pacingShown)\n" } })
      // Who holds `capture` now, by name, read when it changes: Deskbar's lamp (D175, D210).
      let capturing = tree.changing("capturing", { state.lock.withLock { state.desk.capturingText() } })
      state.lock.withLock { state.watchers.append((tree, idle, pacing, capturing)) }
      if prompt { promptFile(tree, client: client, unlocks: granted("lock")) }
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
      if granted("layout") {
        tree.service("layout") { (channel: consuming Handle) throws(Status) in
          try dispatcher.add(RadharcIPC.LayoutProviderServer(channel: channel, impl: LayoutProviderSession(state: state)))
        }
      }
      if granted("shortcuts") {
        gated(tree, "shortcuts", client: client, ns, state) { raw, recorded in
          serveShortcuts(raw, client, recorded: recorded, state)
        }
      }
      if granted("capture") {
        gated(tree, "capture", client: client, ns, state) { raw, recorded in
          serveCapture(raw, client, recorded: recorded, state)
        }
      }
      // The clipboard's entries for the shell's history (D117): each
      // committed after the channel opened that isn't secret.
      if granted("clipboard") {
        let node = tree.stream("clipboard", NodeStream(perChannel: { clipFeedChannel(state) }))
        state.lock.withLock { state.clipReaders.append((tree, node)) }
      }
      if chooser {
        tree.service("chooser") { (channel: consuming Handle) throws(Status) in
          try dispatcher.add(RadharcIPC.ChooserProviderServer(channel: channel, impl: ChooserProviderSession(state: state)))
        }
      }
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
        state.lock.withLock {
          // (Views aren't windows: they show only inside one.)
          state.scene.windows.filter { !$0.isView && (manage || same($0.owner, client)) }.map {
            "\($0.id) \($0.content.x) \($0.content.y) \($0.content.width) \($0.content.height) \($0.id == state.scene.focused ? "focused" : "-") \($0.title)\n"
          }.joined()
        }
      })
      // `pixel` is the screen's contents, a capture's: only where the manifest grants `capture`. One pixel, or an area's
      // samples read under one hold of the lock, so all of them come from one frame, the one numbered in the first line.
      if capture { tree.text("pixel", read: {
        state.lock.withLock {
          let p = state.probe
          if p.cols > 0 { return areaText(state, p) }
          let (x, y) = (p.x, p.y)
          guard x >= 0, y >= 0, x < state.scene.width, y < state.scene.height else { return "outside\n" }
          if state.shadowSecurity.hidesPixel(x, y, locked: state.scene.locked, panel: state.scene.promptLayout?.panel) {
            return "000000\n"
          }
          // What the output shows, read back from the image it shows (never the composed copy, which a
          // frame not yet copied or lost on the way would leave right); black before the first frame is shown.
          return hexColor(state.framebuffer.shown(x: x, y: y) ?? 0) + "\n"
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
      if let ends = try? themes.dispatcher.pair(), (try? (manage ? themes.tree : themes.readOnly).serve(ends.b)) != nil {
        tree.mount("theme", ends.a)
      }
      // The client's tree ends with its last channel: what the state keeps to tell it of changes goes too. (By identity:
      // the tree's own closure holding the tree would be a cycle.)
      let ofTree = ObjectIdentifier(tree)
      tree.lastClosed = {
        state.lock.withLock {
          state.watchers.removeAll { ObjectIdentifier($0.tree) == ofTree }
          state.lockNodes.removeAll { ObjectIdentifier($0.0) == ofTree }
          state.clipReaders.removeAll { ObjectIdentifier($0.0) == ofTree }
        }
      }
      tree.service("compositor") { (channel: consuming Handle) throws(Status) in
        try dispatcher.add(RadharcIPC.CompositorServer(channel: channel, impl: CompositorSession(state: state, client: client, shell: shell)))
      }
      tree.service("windows") { (channel: consuming Handle) throws(Status) in
        let key = state.lock.withLock { () -> UInt64 in
          state.nextSubscriber += 1
          return state.nextSubscriber
        }
        let session = WindowsSession(state: state, end: SubscriberEnd(state: state, key: key), client: client, manage: manage)
        let id = try dispatcher.add(RadharcIPC.WindowsServer(channel: channel, impl: session)) {
          (s: inout RadharcIPC.WindowsServer<WindowsSession>) throws(IPCError<Never>) in
          let news = state.lock.withLock { () -> [RadharcIPC.WindowInfo]? in
            guard let i = state.subscribers.firstIndex(where: { $0.key == key }),
              state.subscribers[i].asked, state.subscribers[i].sent != state.listGeneration
            else { return nil }
            state.subscribers[i].asked = false
            state.subscribers[i].sent = state.listGeneration
            return state.listed
          }
          if let news { try RadharcIPC.WindowsEventSender.sendChanged(session.visible(news), on: s.connection) }
        }
        state.lock.withLock {
          if state.listed.isEmpty { state.listed = state.windowList() }
          state.subscribers.append((key, id, state.listGeneration, false))
        }
      }
    }
    let root = NodeTree(dispatcher: dispatcher)
    root.service("clients") { (channel: consuming Handle) throws(Status) in
      try dispatcher.add(LaunchIPC.ClientsServer(channel: channel, impl: RadharcClients(dispatcher: dispatcher, populate: populate)))
    }
    guard let export = start.export() else { Process.fail("no export (its manifest's `export per-client`)") }
    do throws(Status) { try root.serve(export) } catch { Process.fail("can't serve: \(error.rawValue)") }

    print("radharc: \(state.scene.width)x\(state.scene.height) on "
      + (sink.map { "\(displayName)'s outputs \($0.summary)" } ?? "the boot framebuffer") + ", \(inputs), latch \(admitted)"
      + (handedOver ? ", the console in a window" : ", no console to take over"))
    // Everything, from the first frame on.
    state.lock.withLock { state.scene.damageAll() }
    state.wake()
    dispatcher.run()
    _ = consume pages
    _ = consume latchThread
    Process.fail("stopped serving")
  }
}
