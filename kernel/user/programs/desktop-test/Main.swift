// [BM] desktop-test on Athanor (the native desktop-test of Croi's Radharc, ported in the order Radharc's steps land): Radharc on the boot
// framebuffer as its first clients see it. It opens a window, places it, presents a solid layer and an image over it, and looks at the screen
// through Radharc's `pixel`.
import IPC
import Node
import Radharc
import Settings
import Sys

nonisolated(unsafe) var checks = 0
nonisolated(unsafe) var failures = 0

func check(_ condition: Bool, _ name: StaticString) {
  checks += 1
  if !condition {
    failures += 1
    Log.write("athanor: desktop-test: FAILED: \(name)\n")
  }
}

/// Whether `text` holds `part` (bytes).
func holds(_ text: String, _ part: String) -> Bool {
  let t = Array(text.utf8), p = Array(part.utf8)
  guard p.count <= t.count else { return false }
  for i in 0...(t.count - p.count) where Array(t[i..<i + p.count]) == p { return true }
  return false
}

/// Whether the composed pixel at (x, y) is `rgb`, as Radharc's `pixel` reads it (compared as bytes: String's == needs Unicode tables).
func pixel(_ ns: Namespace, _ x: Int, _ y: Int, is rgb: String) -> Bool {
  guard var p = try? ns.open("/svc/windows/pixel"), (try? p.writeText("\(x) \(y)")) != nil, let text = try? p.readText() else { return false }
  return text.utf8.filter { $0 != 0x0A }.elementsEqual(rgb.utf8)
}

/// Waits for `want` in the window's events, up to `seconds`.
func waitFor(_ client: inout RadharcIPC.WindowClient, seconds: Int64, _ want: (RadharcIPC.WindowEvent) -> Bool) -> Bool {
  let deadline = Clock.monotonic() + seconds * 1_000_000_000
  while let e = try? client.nextEvent(deadline: deadline) {
    if want(e) { return true }
  }
  return false
}

/// An image the client draws into: its Memory mapped, and the fence it raises.
final class SharedImage {
  let mapping: Mapping
  let fence: Counter
  init(mapping: consuming Mapping, fence: consuming Counter) { self.mapping = mapping; self.fence = fence }
}

/// Image `id` of `width` by `height`, its pixels filled by `fill`, added to `window`.
func addImage(_ window: inout RadharcIPC.WindowClient, id: UInt32, width: Int, height: Int, fill: (Int) -> UInt32) -> SharedImage? {
  let bytes = width * height * 4
  guard let memory = try? Memory.create(pages: UInt64((bytes + 4095) / 4096)), let mapping = try? Mapping(memory, length: UInt64(bytes)),
    let fence = try? Counter.create(), let theirs = try? fence.duplicate(), let shared = try? memory.duplicate(Rights.mapRead | Rights.grant)
  else { return nil }
  var fenceMemory: Handle?, fenceSignal: Handle?
  theirs.take(memory: &fenceMemory, signal: &fenceSignal)
  guard let fm = fenceMemory, let fs = fenceSignal else { return nil }
  let p = unsafe mapping.address.assumingMemoryBound(to: UInt32.self)
  for i in 0..<(width * height) { unsafe p[i] = fill(i) }
  let added = (try? window.addImage(id: id, vmo: shared, width: UInt32(width), height: UInt32(height), stride: UInt32(width),
                                    fence: fm, signal: fs)) != nil
  return added ? SharedImage(mapping: mapping, fence: fence) : nil
}

func run(_ started: Startup) throws(Status) {
  // The process's one namespace: Kit and the SDK, which the checks use too, find it there.
  guard let ns = Namespace.process else { Process.fail("desktop-test: FAILED: no namespace") }
  if started.args.count > 1, started.args[1] == "apps" { appsChecks(ns) }
  // The system log's window opens first (it serves only once open), so that this one is the one that has focus.
  _ = until { holds(ns.readText("/mnt/console/status") ?? "", "\nwindow ") }
  let status = ns.readText("/svc/windows/status") ?? ""
  Log.write("athanor: desktop-test: radharc: \(status)")
  check(holds(status, "display framebuffer "), "Radharc is on the boot framebuffer")
  check(holds(status, "input keys /dev/kbd, pointer /dev/mouse"), "Radharc reads the keyboard and the pointer")

  guard let cap = try? ns.connect("/svc/windows/compositor") else {
    Process.fail("desktop-test: FAILED: /svc/windows/compositor")
  }
  var compositor = RadharcIPC.CompositorClient(channel: cap)
  let screen = try? compositor.screen()
  check(screen.map { $0.width >= 640 && $0.height >= 480 } == true, "the screen is the framebuffer's")
  // The checks are in the pixels of a scale of 100%, which a big screen's own scale isn't (1920 by 1080's is 150%, radharc(4)).
  check(ns.writeText("/svc/windows/ctl", "scale 100\n") && until { holds(ns.readText("/svc/windows/status") ?? "", "\nscale 100%\n") },
        "ctl sets the UI scale to 100%")
  findNeeds(ns)
  let (w, h) = (200, 120)
  guard let opened = try? compositor.open(title: "desktop-test", width: UInt32(w), height: UInt32(h)) else {
    Process.fail("desktop-test: FAILED: a window opens")
  }
  var windowCap: Handle?, inputMemory: Handle?, doorbell: Handle?
  let first = opened.take(window: &windowCap, input: &inputMemory, doorbell: &doorbell)
  guard let wcap = windowCap else { Process.fail("desktop-test: FAILED: its window's session") }
  var window = RadharcIPC.WindowClient(channel: wcap)
  let configured = first.width == UInt32(w) && first.height == UInt32(h) && first.focused
  if !configured {
    Log.write("athanor: desktop-test: its first configure is \(first.width) by \(first.height), " + (first.focused ? "focused" : "not focused") + "\n")
  }
  check(configured, "its first configure: its size, focused")
  check((try? window.place(x: 100, y: 100)) != nil, "it places itself")
  // An image of 40 by 20, its first row red, the rest green.
  let image = addImage(&window, id: 1, width: 40, height: 20) { $0 < 40 ? 0x00FF_0000 : 0x0000_FF00 }
  check(image != nil, "it adds an image")
  try? image?.fence.add(1)
  let all = RadharcIPC.Area(x: 0, y: 0, width: Int32(w), height: Int32(h))
  let presented = (try? window.present(
    seq: first.seq, width: UInt32(w), height: UInt32(h),
    layers: [RadharcIPC.Layer(image: 0, color: 0x0033_6699, area: all),
             RadharcIPC.Layer(image: 1, color: 0, area: RadharcIPC.Area(x: 10, y: 10, width: 40, height: 20))],
    damage: [], acquire: 1, number: 1)) != nil
  check(presented, "it presents")
  var credits: UInt32 = 0
  check(waitFor(&window, seconds: 10) { e in
    if case .frame(let f) = e, f.presented == 1 {
      credits = f.credits
      return true
    }
    return false
  }, "a frame for its present")
  check(credits == 1, "the frame gives its credit back")
  // Where it is now, from the list: its content at 100, 100.
  let list = ns.readText("/svc/windows/list") ?? ""
  Log.write("athanor: desktop-test: the list: \(list)")
  if list.utf8.isEmpty {
    if var f = try? ns.open("/svc/windows/list") {
      do { let t = try f.readText(); Log.write("athanor: desktop-test: reopened: \(t)\n") } catch { Log.write("athanor: desktop-test: list error\n") }
    }
  }
  Log.write("athanor: desktop-test: status now: \(ns.readText("/svc/windows/status") ?? "none")")
  check(holds(list, " 100 100 200 120 focused desktop-test\n"), "the list has it where it placed itself, focused")
  check(pixel(ns, 150, 180, is: "336699"), "the solid layer is on the screen")
  check(pixel(ns, 110, 110, is: "ff0000") && pixel(ns, 149, 110, is: "ff0000"), "the image's first row")
  check(pixel(ns, 120, 125, is: "00ff00"), "the image's second color")
  colourChecks(ns, &window, seq: first.seq, size: (w, h))
  // Input: a key to the focused window.
  guard let inMem = inputMemory, let dbSig = doorbell, let ringMap = try? Mapping(inMem, length: UInt64(WindowInput.memoryBytes)) else {
    Process.fail("athanor: desktop-test: FAILED: its input ring")
  }
  let bell = Bell(signal: dbSig, mapping: ringMap)
  guard var ring = unsafe InputConsumer(attaching: bell.mapping.address, size: WindowInput.size) else {
    Process.fail("athanor: desktop-test: FAILED: its input ring")
  }
  print("qemu: sendkey a")
  var key: InputEvent? = nil
  let typed = waitFor(&ring, bell, seconds: 20) { e in
    if e.kind == .keyDown { key = e }
    return e.kind == .keyDown
  }
  checkInput(typed && key?.code == 0x04 && key?.character == 0x61, "a key typed comes to the focused window: a, usage 4")
  storeChecks(ns)
  keyboardRepeatChecks(ns, &ring, bell)
  pointerChecks(ns, &ring, bell)
  promptChecks(ns, screen: (Int(screen?.width ?? 0), Int(screen?.height ?? 0)), &ring, bell)
  consoleChecks(ns)
  restartChecks(ns)
  clipboardChecks(ns, &ring, bell)
  frameChecks(ns, &compositor, &ring, bell, &window, screen: (Int(screen?.width ?? 0), Int(screen?.height ?? 0)))
  mailboxChecks(ns, &compositor)
  floodChecks(ns, &compositor)
  deafChecks(ns, &compositor)
  resizableImageChecks(&compositor)
  viewChecks(ns, &compositor)
  let scr = (width: Int(screen?.width ?? 640), height: Int(screen?.height ?? 480))
  let theme = themeChecks(ns, screen: scr)
  scaleChecks(ns, &compositor, theme: theme, screen: scr)
  popupChecks(ns)
  _ = consume window
  Log.write(summary())
  Process.exit(code: failures == 0 ? 0 : 1)
}

@main struct DesktopTest {
  static func main() {
    do throws(Status) { try run(Startup.current) } catch { Process.exit(code: 0xe000 | UInt64(error.rawValue)) }
    Process.exit(code: 0)
  }
}

/// The client end of a window the compositor opened: its session attached to the window's capability. `input` and `doorbell` get the
/// ring's Memory and the doorbell Signal where the caller wants them.
func windowClient(_ opened: consuming RadharcIPC.Opened, input: inout Handle?, doorbell: inout Handle?) -> RadharcIPC.WindowClient {
  var window: Handle?
  _ = opened.take(window: &window, input: &input, doorbell: &doorbell)
  guard let cap = window else { Process.fail("athanor: desktop-test: FAILED: a window's session") }
  return RadharcIPC.WindowClient(channel: cap)
}

func windowClient(_ opened: consuming RadharcIPC.Opened) -> RadharcIPC.WindowClient {
  var input: Handle?, doorbell: Handle?
  return windowClient(opened, input: &input, doorbell: &doorbell)
}

/// A window's input doorbell: the word in its input Memory (Radharc adds to it) and the Signal raised after.
final class Bell {
  let signal: Handle
  let mapping: Mapping
  init(signal: consuming Handle, mapping: consuming Mapping) { self.signal = signal; self.mapping = mapping }
  var value: Int64 { Int64(bitPattern: ath_load64(mapping.base + UInt64(WindowInput.doorbellOffset))) }
  /// Sleeps until the word passes `seen` or `deadline` (monotonic ns).
  func wait(past seen: Int64, deadline: Int64) {
    while value <= seen {
      if (try? Signal.wait(signal, mask: 1, deadline: UInt64(max(deadline, 2)))) == nil { return }
    }
  }
}

/// The composed pixel at (x, y) as Radharc's `pixel` reads it, 0xRRGGBB.
func composedPixel(_ ns: Namespace, _ x: Int, _ y: Int) -> UInt32? {
  guard var p = try? ns.open("/svc/windows/pixel"), (try? p.writeText("\(x) \(y)")) != nil,
    let text = try? p.readText()
  else { return nil }
  var v: UInt32 = 0
  var digits = 0
  for c in text.utf8 {
    switch c {
    case 0x30...0x39: v = v << 4 | UInt32(c - 0x30)
    case 0x61...0x66: v = v << 4 | UInt32(c - 0x61 + 10)
    default: continue
    }
    digits += 1
  }
  return digits == 6 ? v : nil
}

/// `v` as six hex digits, as `pixel` reads one.
func hex6(_ v: UInt32) -> String {
  var digits: [UInt8] = []
  for shift in stride(from: 20, through: 0, by: -4) {
    let d = UInt8((v >> UInt32(shift)) & 0xF)
    digits.append(d < 10 ? 0x30 + d : 0x57 + d)
  }
  return String(decoding: digits, as: UTF8.self)
}

/// The place and size (x, y, width, height) of the window titled `title` in `/svc/windows/list`, whose lines are
/// `id x y w h [focused] title` (bytes: Embedded String has no suffix test).
/// The brightest channel of a pixel.
func brightest(_ p: UInt32) -> UInt32 { max(p >> 16 & 0xFF, p >> 8 & 0xFF, p & 0xFF) }

/// 120; the content's first row below the tab; a drag on an edge resizes, one in the client's own corner reaches the
/// client; a window that says it is not resizable keeps its size; zoom leaves a panel's corner; and the window put back.
/// Every check waits on state (the pixels drawn, the list's rectangle), never on a time.

/// The console (the harness reads `qemu:` lines to press keys and move the pointer).
func print(_ text: String) { Log.write(text + "\n") }

/// The flooding window's session, for the flooding thread.
enum FloodShared { nonisolated(unsafe) static var cap: Handle? }
