// [BM] The desktop-test's sections after the first, ported as the pieces they need land (Croi's native desktop-test, section by section).
import IPC
import Light
import Node
import Radharc
import Settings
import Themes
import Sys

func waitFor(_ ring: inout InputConsumer, _ doorbell: Bell, seconds: Int64,
           _ want: (InputEvent) -> Bool) -> Bool
{
  guard hasInput else { return false }
  let deadline = Clock.monotonic() + seconds * 1_000_000_000
  while Clock.monotonic() < deadline {
    while let e = ring.pop() {
      if want(e) { return true }
    }
    let rung = doorbell.value
    if ring.prepareSleep() { doorbell.wait(past: rung, deadline: deadline) }
    ring.endSleep()
  }
  return false
}

/// The numbers on Radharc's status line `word ...`.
func statusNumbers(_ ns: Namespace, _ word: String) -> [Int] {
  let line = Array((ns.readText("/svc/windows/status") ?? "").utf8).split(separator: 0x0A)
    .first { $0.starts(with: Array((word + " ").utf8)) } ?? []
  return line.split(separator: 0x20).dropFirst().filter { $0.allSatisfy { $0 >= 0x30 && $0 <= 0x39 } }
    .map { $0.reduce(0) { $0 * 10 + Int($1) - 0x30 } }
}

func heard(_ windows: inout RadharcIPC.WindowsClient, seconds: Int) -> Bool {
  let deadline = Clock.monotonic() + Int64(seconds) * 1_000_000_000
  guard let e = try? windows.nextEvent(deadline: deadline), case .changed = e else { return false }
  return true
}

/// Moves window `id`, then calls again: that call returns once Radharc has sent what the move made it send.
func moved(_ windows: inout RadharcIPC.WindowsClient, _ id: UInt32, _ x: Int32) -> Bool {
  (try? windows.move(id: id, x: x, y: 100)) != nil && (try? windows.hidden()) != nil
}

/// The frame (D199): Platinum Indigo's pixels at their documented offsets around the window placed at (100, 100), 200 by
/// 120; the content's first row below the tab; a drag on an edge resizes, one in the client's own corner reaches the
/// client; a window that says it is not resizable keeps its size; zoom leaves a panel's corner; and the window put back.
/// Every check waits on state (the pixels drawn, the list's rectangle), never on a time.
func frameChecks(_ ns: Namespace, _ compositor: inout RadharcIPC.CompositorClient, _ ring: inout InputConsumer,
                 _ doorbell: Bell, _ window: inout RadharcIPC.WindowClient, screen: (Int, Int))
{
  func until(_ done: () -> Bool) -> Bool {
    let deadline = Clock.monotonic() + 20_000_000_000
    while !done() {
      if Clock.monotonic() > deadline { return false }
      sleep(until: Clock.monotonic() + 20_000_000)
    }
    return true
  }
  /// My window's id and its content (x, y, width, height), from the list.
  func mine() -> (id: UInt32, rect: [Int])? {
    for line in Array((ns.readText("/svc/windows/list") ?? "").utf8).split(separator: 0x0A) {
      let s = String(decoding: line, as: UTF8.self)
      guard holds(s, " desktop-test") else { continue }
      let n = line.split(separator: 0x20).prefix(5).map { $0.reduce(0) { $0 * 10 + Int($1) - 0x30 } }
      if n.count == 5 { return (UInt32(n[0]), Array(n.dropFirst())) }
    }
    return nil
  }
  func rect() -> [Int] { mine()?.rect ?? [] }
  func move(_ x: Int, _ y: Int) -> Bool {
    guard hasInput else { return false }
    let p = statusNumbers(ns, "pointer")
    guard p.count == 2 else { return false }
    print("qemu: mouse_move \(x - p[0]) \(y - p[1])")
    return until { statusNumbers(ns, "pointer") == [x, y] }
  }
  /// Press at (x, y), drag to (x2, y2), release.
  func drag(_ x: Int, _ y: Int, to x2: Int, _ y2: Int) -> Bool {
    guard move(x, y) else { return false }
    let buttons = buttonsRouted(ns)
    print("qemu: mouse_button 1")
    guard move(x2, y2) else { return false }
    print("qemu: mouse_button 0")
    return until { buttonsRouted(ns) >= buttons + 2 }
  }
  guard let me = mine(), let wch = try? ns.connect("/svc/windows/windows") else {
    check(false, "the frame's checks find the window")
    return
  }
  var windows = RadharcIPC.WindowsClient(channel: wch)
  check(me.rect == [100, 100, 200, 120], "the window is where it placed itself")

  // The frame's pixels: Platinum Indigo's 5 px border outside the content (95..99, 300..304; rows 95..99 and 220..224),
  // lit from the top left, the outermost pixel darkest at the bottom and right.
  check(until { pixel(ns, 96, 160, is: "f9f7f1") }, "the left border's second pixel is the light")
  check(until { pixel(ns, 97, 160, is: "d8d4cb") }, "its third is the frame's own colour")
  check(until { pixel(ns, 304, 160, is: "2b2618") && pixel(ns, 302, 160, is: "d8d4cb") }, "the right border's outermost pixel is the darkest")
  check(until { pixel(ns, 200, 224, is: "2b2618") && pixel(ns, 200, 222, is: "d8d4cb") }, "the bottom border's, the same")
  // The corner's marks, a grip's length (22) from the corner, across the border.
  check(until { pixel(ns, 302, 203, is: "827d72") && pixel(ns, 283, 222, is: "827d72") }, "the corner is marked 22 pixels from it")
  // The content starts below the tab and the border: its first row is the client's, the rows above are the frame's.
  check(pixel(ns, 150, 100, is: "336699") && !pixel(ns, 150, 99, is: "336699") && !pixel(ns, 150, 95, is: "336699"),
        "the content's first row is below the border and the tab")
  check(!pixel(ns, 120, 90, is: "3f5868") && !pixel(ns, 120, 90, is: "336699"), "the tab is above the border, on the frame")

  // The window's shadow (D200, Platinum Indigo's `window.shadow`: 2 right, 3 down, blurred over 7): a pixel just outside
  // the frame's bottom right (the frame is 95..304 by 70..224) is darker than the desk, one beside the bottom edge and
  // one beside the right edge too, a pixel far away is the desk, and the room it takes is 10 pixels, not more.
  // Only the desk lies under those pixels: the system log window, which a pixel there would be over, shows text that
  // moves, and "darker than the desk" over bright text is not what the shadow makes it. It is moved below them, and
  // the checks wait on the desk showing beside the frame, which is when it has gone.
  let log = (try? windows.entries())?.first { $0.title.utf8.elementsEqual("System log".utf8) }
  if let log { check((try? windows.move(id: log.id, x: 32, y: 320)) != nil, "the system log window moves below the shadow") }
  check(until { pixel(ns, 330, 160, is: "3f5868") && pixel(ns, 200, 240, is: "3f5868") }, "the desk shows beside the frame")
  let desk = brightest(0x3F_5868)
  func darker(_ x: Int, _ y: Int) -> Bool { composedPixel(ns, x, y).map { brightest($0) < desk } ?? false }
  check(until { darker(306, 225) }, "a pixel just outside the frame's bottom right is darker than the desk")
  check(darker(306, 160) && darker(200, 226), "and beside its right edge and below its bottom one")
  check(pixel(ns, 20, 20, is: "3f5868") && pixel(ns, 790, 10, is: "3f5868") && pixel(ns, 5, 5, is: "3f5868"),
        "far from the window the desk is the desk")
  check(composedPixel(ns, 306, 160).flatMap { a in composedPixel(ns, 312, 160).map { brightest(a) <= brightest($0) } } ?? false,
        "the shadow is darker next to the frame than farther from it")

  // A press in the client's own corner reaches the client, and resizes nothing.
  checkInput(move(298, 218), "the pointer goes to the content's last pixel")
  print("qemu: mouse_button 1")
  let pressed = waitFor(&ring, doorbell, seconds: 20) { $0.kind == .buttonDown }
  print("qemu: mouse_button 0")
  _ = waitFor(&ring, doorbell, seconds: 20) { $0.kind == .buttonUp }
  checkInput(pressed && rect() == [100, 100, 200, 120], "a press in the client's corner is the client's")

  // A drag on an edge resizes: the right edge wider, the left one wider and moving the content's corner.
  checkInput(drag(302, 160, to: 342, 160) && until { rect() == [100, 100, 240, 120] }, "a drag on the right edge resizes")
  checkInput(drag(97, 160, to: 87, 160) && until { rect() == [90, 100, 250, 120] }, "a drag on the left edge resizes and moves it")
  checkInput(drag(150, 97, to: 150, 87) && until { rect() == [90, 90, 250, 130] }, "a drag on the top edge resizes")
  checkInput(drag(200, 223, to: 200, 233) && until { rect() == [90, 90, 250, 140] }, "a drag on the bottom edge resizes")

  // Not resizable: the same drag does nothing.
  check((try? window.setLimits(flags: 1, minWidth: 0, minHeight: 0)) != nil, "it says it is not resizable")
  checkInput(move(100, 100), "the pointer moves aside")
  checkInput(drag(342, 160, to: 380, 160), "the edge is dragged")
  checkInput(rect() == [90, 90, 250, 140], "a window that is not resizable keeps its size")
  check((try? window.setLimits(flags: 0, minWidth: 0, minHeight: 0)) != nil, "and resizable again")

  // Zoom leaves a panel's corner: a panel at the screen's top right, 150 by 300; the window zoomed lies left of it.
  let unzoomed = rect()
  if let opened = try? compositor.open(title: "panel", width: 150, height: 300) {
    var bar = windowClient(opened)
    check((try? bar.setPanel(true)) != nil && (try? bar.place(x: Int32(screen.0 - 158), y: 8)) != nil,
          "a panel opens in the corner")
    check((try? windows.zoom(id: me.id)) != nil && until { rect().count == 4 && rect()[2] > 300 }, "the window zooms")
    let z = rect()
    check(z.count == 4 && z[0] + z[2] + 5 <= screen.0 - 158 && z[1] > 25 && z[1] < 35 && z[1] + z[3] + 5 == screen.1,
          "zoomed, its frame is left of the panel and fills the screen's height")
    check((try? windows.zoom(id: me.id)) != nil && until { rect() == unzoomed }, "zoomed again, it is back")
    _ = consume bar
  } else {
    check(false, "a panel opens")
  }

  // Put back where the rest of the checks have it.
  check((try? windows.resize(id: me.id, width: 200, height: 120)) != nil && (try? windows.move(id: me.id, x: 100, y: 100)) != nil
          && until { rect() == [100, 100, 200, 120] }, "the window is put back")
  check(until { pixel(ns, 150, 180, is: "336699") }, "and drawn again")

  // The list's events go only to a connection that asks, one for each ask: a connection that only calls (as terminal's and
  // Deskbar's do) is sent nothing, however much changes, so its channel never fills (the kernel kills the writer).
  check(!heard(&windows, seconds: 0), "a connection that never asked has heard nothing")
  check((try? windows.watch()) != nil && heard(&windows, seconds: 20), "asked, it hears of the changes made before")
  check(moved(&windows, me.id, 104) && !heard(&windows, seconds: 0), "and nothing more until it asks again")
  check((try? windows.watch()) != nil && heard(&windows, seconds: 20), "asked again, it hears of that change")
  check(moved(&windows, me.id, 100) && (try? windows.watch()) != nil && heard(&windows, seconds: 20), "and of one after that")
  _ = consume windows
}


/// Mailbox (D184): a window presenting faster than the vblank is never refused, and each present drawn replaces the one
/// queued before it, whose image is free once the next is shown; a present not yet drawn leaves the drawn one before it to
/// be shown, and is shown once drawn. The window is closed after.
func mailboxChecks(_ ns: Namespace, _ compositor: inout RadharcIPC.CompositorClient) {
  let size = 64
  guard let opened = try? compositor.open(title: "mailbox", width: UInt32(size), height: UInt32(size)) else {
    check(false, "a mailbox window opens")
    return
  }
  let first = opened.first
  var window = windowClient(opened)
  check((try? window.place(x: 400, y: 300)) != nil && (try? window.setPresentMode(.mailbox)) != nil,
        "it places itself and presents mailbox")
  // Three images: red, green and blue.
  var made: [SharedImage] = []
  for (k, colour) in [0x00C0_1010, 0x0010_C010, 0x0010_10C0].enumerated() {
    guard let image = addImage(&window, id: UInt32(k + 1), width: size, height: size, fill: { _ in UInt32(colour) }) else {
      check(false, "the mailbox window takes its images")
      return
    }
    made.append(image)
  }
  let images = made
  let all = RadharcIPC.Area(x: 0, y: 0, width: Int32(size), height: Int32(size))
  /// Present `number` of image `k` (0 to 2), drawn now or not.
  func present(_ window: inout RadharcIPC.WindowClient, _ k: Int, _ number: Int64, drawn: Bool) -> Bool {
    let now = images[k].fence.read(0)
    if drawn, now < number { try? images[k].fence.add(number - now, index: 0) }
    return (try? window.present(seq: first.seq, width: UInt32(size), height: UInt32(size),
                                layers: [RadharcIPC.Layer(image: UInt32(k + 1), color: 0, area: all)], damage: [],
                                acquire: number, number: number)) != nil
  }
  func released(_ k: Int) -> Int64 { images[k].fence.read(1) }
  func until(_ done: () -> Bool) -> Bool {
    let deadline = Clock.monotonic() + 15_000_000_000
    while !done() {
      if Clock.monotonic() > deadline { return false }
      sleep(until: Clock.monotonic() + 20_000_000)
    }
    return true
  }
  func frame(_ window: inout RadharcIPC.WindowClient, _ number: Int64) -> Bool {
    waitFor(&window, seconds: 60) { e in
      if case .frame(let f) = e { return f.presented == number }
      return false
    }
  }
  check(present(&window, 0, 1, drawn: true) && frame(&window, 1), "red is shown")
  // Green and blue in turn, as fast as the calls go: none refused.
  var refused = 0
  for n in Int64(2)...31 {
    let k = 1 + Int(n % 2)
    if !present(&window, k, n, drawn: true) { refused += 1 }
  }
  check(refused == 0, "no mailbox present is refused (noCredit)")
  check(frame(&window, 31) && pixel(ns, 420, 320, is: "1010c0"), "the last is shown")
  // How many were replaced and how many a vblank showed depends on the vblanks between the calls; what holds however
  // they fell is that once the last is shown, every image but its own is free (green's last was present 30, the red's 1).
  check(until { released(1) >= 30 && released(0) >= 1 }, "every other image is free once the last is shown")
  check((statusNumbers(ns, "mailbox").first ?? 0) >= 1, "status counts the mailbox window")
  // Green drawn and red not yet: green is shown, red waits; drawn, red is shown and green is free.
  check(present(&window, 1, 32, drawn: true) && present(&window, 0, 33, drawn: false), "a drawn present and one not")
  check(frame(&window, 32) && pixel(ns, 420, 320, is: "10c010"), "the drawn one is shown")
  sleep(until: Clock.monotonic() + 100_000_000)
  check(pixel(ns, 420, 320, is: "10c010") && released(0) < 33, "the one not drawn waits")
  let now0 = images[0].fence.read(0)
  if now0 < 33 { try? images[0].fence.add(33 - now0, index: 0) }
  check(frame(&window, 33) && pixel(ns, 420, 320, is: "c01010") && released(1) >= 32, "drawn, it is shown")
  _ = consume window
  withExtendedLifetime(images) {}
}

/// A window presenting mailbox as fast as the calls go must not starve input or other clients (D197): while a thread of
/// this program presents in a loop, the pointer follows moves injected through QEMU, each applied (its position in
/// status), and another client's call is answered. Waits on state; only a hang ends a wait.
nonisolated(unsafe) var floodStop: UInt64 = 0
nonisolated(unsafe) var floodPresents: UInt64 = 0
nonisolated(unsafe) var floodDone: UInt64 = 0

func floodChecks(_ ns: Namespace, _ compositor: inout RadharcIPC.CompositorClient) {
  let size = 64
  guard let opened = try? compositor.open(title: "flood", width: UInt32(size), height: UInt32(size)) else {
    check(false, "a flooding window opens")
    return
  }
  var wcap: Handle?, inputMemory: Handle?, bellSignal: Handle?
  let first = opened.take(window: &wcap, input: &inputMemory, doorbell: &bellSignal)
  guard let wcap else {
    check(false, "the flooding window's session")
    return
  }
  var window = RadharcIPC.WindowClient(channel: wcap)
  guard (try? window.place(x: 500, y: 400)) != nil, (try? window.setPresentMode(.mailbox)) != nil,
    let image = addImage(&window, id: 1, width: size, height: size, fill: { _ in 0x00A0_A0A0 })
  else {
    check(false, "the flooding window's image")
    return
  }
  // The flooder is a thread of its own, which goes on with the window's session (a window has one).
  FloodShared.cap = window.takeConnection().takeChannel()
  let seq = first.seq
  floodPresents = 0
  floodStop = 0
  floodDone = 0
  let flooder = try? Thread.spawn {
    guard let cap = FloodShared.cap.take() else { floodDone = 1; return }
    var client = RadharcIPC.WindowClient(channel: cap)
    let all = RadharcIPC.Area(x: 0, y: 0, width: Int32(size), height: Int32(size))
    var number: Int64 = 0
    while ath_load64(address(of: &floodStop)) == 0 {
      number += 1
      try? image.fence.add(1, index: 0)
      _ = try? client.present(seq: seq, width: UInt32(size), height: UInt32(size),
                              layers: [RadharcIPC.Layer(image: 1, color: 0, area: all)], damage: [],
                              acquire: number, number: number)
      _ = ath_add64(address(of: &floodPresents), 1)
    }
    _ = consume client
    _ = ath_add64(address(of: &floodDone), 1)
  }
  check(flooder != nil, "a thread floods presents")
  func pointerNow() -> [Int] { statusNumbers(ns, "pointer") }
  func until(_ done: () -> Bool) -> Bool {
    let deadline = Clock.monotonic() + 20_000_000_000
    while !done() {
      if Clock.monotonic() > deadline { return false }
      sleep(until: Clock.monotonic() + 5_000_000)
    }
    return true
  }
  _ = until { Int(ath_load64(address(of: &floodPresents))) > 100 }
  // The pointer, moved a few times while the flood goes on, is where it was moved to each time.
  var followed = 0
  let targets = [(300, 300), (320, 310), (340, 320), (360, 330), (380, 340), (300, 300)]
  for (x, y) in targets where hasInput {
    let at = pointerNow()
    guard at.count == 2 else { break }
    print("qemu: mouse_move \(x - at[0]) \(y - at[1])")
    if until({ pointerNow() == [x, y] }) { followed += 1 }
  }
  checkInput(followed == targets.count, "the pointer follows the moves made while a mailbox window floods presents")
  // Another client's call is answered: the list holds the flooding window.
  let list = ns.readText("/svc/windows/list") ?? ""
  check(holds(list, " flood\n"), "another client's call is answered while a mailbox window floods presents")
  let count = Int(ath_load64(address(of: &floodPresents)))
  check(until { Int(ath_load64(address(of: &floodPresents))) > count + 100 }, "it keeps presenting")
  _ = ath_add64(address(of: &floodStop), 1)
  _ = until { ath_load64(address(of: &floodDone)) != 0 }
}

/// A window that never reads its events, moved more times than a channel holds messages (D213): Radharc lives, queues
/// no more than its limit for it, and told that it has read, sends where the window is now.
func deafChecks(_ ns: Namespace, _ compositor: inout RadharcIPC.CompositorClient) {
  guard let opened = try? compositor.open(title: "deaf", width: 64, height: 64), let ch = try? ns.connect("/svc/windows/windows")
  else {
    check(false, "a window that won't read opens")
    return
  }
  var window = windowClient(opened)
  var windows = RadharcIPC.WindowsClient(channel: ch)
  guard (try? window.place(x: 100, y: 100)) != nil, let id = try? window.listID() else {
    check(false, "it places itself")
    return
  }
  // Moves that come faster than Radharc sends are told as one, the last: so each is seen to have come before the next, until its limit is there.
  let full = Int(EventFlow.limit), giveUp = Clock.monotonic() + 60_000_000_000
  var filled = 0
  while window.connection.unread < full, Clock.monotonic() < giveUp {
    let before = window.connection.unread
    guard moved(&windows, id, 101 + Int32(filled % 300)) else { break }
    filled += 1
    while window.connection.unread <= before, window.connection.unread < full, Clock.monotonic() < giveUp { sleep(until: Clock.monotonic() + 1_000_000) }
  }
  var done = 0
  while done < 4000 && moved(&windows, id, 100 + Int32(done % 300)) { done += 1 }
  check(done == 4000, "Radharc outlives 4000 moves of a window that reads nothing")
  var read = 0
  var reader = EventReader()
  var at: Int32 = -1
  func take(_ deadline: Int64) -> Bool {
    guard let e = try? window.nextEvent(deadline: deadline) else { return false }
    read += 1
    if case .moved(let x, _) = e { at = x }
    return true
  }
  while take(0) {}
  let limited = read >= full && read < full + 64
  if !limited { Log.write("athanor: desktop-test: \(read) events were queued for a window that reads nothing, the limit \(full); \(filled) moves filled it\n") }
  check(limited, "no more than its limit was queued for it")
  // What it read, reported: Radharc sends what it held, the last move (done 3999: 100 + 99).
  _ = try? window.heard(events: UInt32(read))
  let deadline = Clock.monotonic() + 20_000_000_000
  while at != 199 && take(deadline) {
    if let n = reader.read() { _ = try? window.heard(events: n) }
  }
  check(at == 199, "told it has read, Radharc sends where the window is now")
}

/// Review (wave 6): an image in a VMO its client can resize is refused, as Node refuses one (CROI_VM_REQUIRE_NON_RESIZABLE):
/// the client could shrink it, or back it with a pager it never serves, under the compositor that reads it to compose.
func resizableImageChecks(_ compositor: inout RadharcIPC.CompositorClient) {
  guard let opened = try? compositor.open(title: "resizable", width: 64, height: 64) else {
    check(false, "a window for a resizable image opens")
    return
  }
  var window = windowClient(opened)
  let made = sys(Call.memCreate, 8, 4, 16, 0)
  guard made.status == 0, let fence = try? Counter.create(), let theirs = try? fence.duplicate() else {
    check(false, "a resizable Memory is made")
    return
  }
  var fenceMemory: Handle?, fenceSignal: Handle?
  theirs.take(memory: &fenceMemory, signal: &fenceSignal)
  guard let fm = fenceMemory, let fs = fenceSignal else { return }
  let taken = (try? window.addImage(id: 1, vmo: Handle(raw: made.r1), width: 64, height: 64, stride: 64, fence: fm, signal: fs)) != nil
  check(!taken, "an image in a VMO its client can resize is refused")
  _ = consume window
}


/// What the window's ring gets while a key is held until its first repeat has come (no time is guessed: the key is released when
/// the repeat is seen): the press, the repeats and whether the release came.
func holdKey(_ name: String, _ ring: inout InputConsumer, _ bell: Bell)
  -> (press: InputEvent?, repeats: [InputEvent], released: Bool)
{
  print("qemu: keydown \(name)")
  var press: InputEvent? = nil
  var repeats: [InputEvent] = []
  var released = false
  var letGo = false
  _ = waitFor(&ring, bell, seconds: 60) { e in
    if e.kind == .keyDown && e.flags & InputEvent.isRepeat == 0 && press == nil {
      press = e
    } else if e.kind == .keyDown {
      repeats.append(e)
      if !letGo {
        letGo = true
        print("qemu: keyup \(name)")
      }
    } else if e.kind == .keyUp {
      released = true
      return true
    }
    return false
  }
  return (press, repeats, released)
}

/// What Radharc says of the keyboard, and what Settings hold now, for a check of the repeat that failed.
func sayRepeat(_ ns: Namespace, _ why: String) {
  let line = Array((ns.readText("/svc/windows/status") ?? "no status").utf8).split(separator: 0x0A)
    .first { $0.starts(with: Array("keyboard ".utf8)) || $0.starts(with: Array("no status".utf8)) } ?? []
  var held = ""
  for (name, value) in Settings.read("Keyboard", ns) {
    held += " " + name + "="
    switch value {
    case .int(let n): held += String(n)
    case .string(let s): held += s
    case .bool(let b): held += b ? "true" : "false"
    default: held += "?"
    }
  }
  Log.write("athanor: desktop-test: \(why): " + String(decoding: line, as: UTF8.self) + "; /data holds" + (held.isEmpty ? " nothing" : held) + "\n")
}

/// Key repeat at the defaults (radharc(4)): a held key repeats after the delay and stops on release, and nothing repeats with no key
/// held. (The delay and rate Settings hold, and the layout, are checked with Settings.)
func keyboardRepeatChecks(_ ns: Namespace, _ ring: inout InputConsumer, _ bell: Bell) {
  func keyboard() -> [Int] {
    let line = Array((ns.readText("/svc/windows/status") ?? "").utf8).split(separator: 0x0A)
      .first { $0.starts(with: Array("keyboard ".utf8)) } ?? []
    return line.split(separator: 0x20).filter { $0.allSatisfy { $0 >= 0x30 && $0 <= 0x39 } }
      .map { $0.reduce(0) { $0 * 10 + Int($1) - 0x30 } }  // delay, rate, repeats sent
  }
  _ = waitFor(&ring, bell, seconds: 5) { $0.kind == .keyUp }
  // (Radharc follows Settings as they change: the delay that storeChecks put back, after it was seen to follow another, may not have reached it yet.)
  let settled = Clock.monotonic() + 20_000_000_000
  while keyboard().prefix(2) != [500, 30], Clock.monotonic() < settled { sleep(until: Clock.monotonic() + 20_000_000) }
  let idle = keyboard()
  if idle.prefix(2) != [500, 30] { sayRepeat(ns, "Radharc has not followed Settings") }
  check(idle.count == 3 && idle[0] == 500 && idle[1] == 30, "Radharc says the default repeat: 500 ms, 30 a second")
  check(!waitFor(&ring, bell, seconds: 2) { $0.kind == .keyDown } && keyboard().last == idle.last, "with no key held nothing repeats")
  guard hasInput, hasVolume else { return skip(18) }
  let held = holdKey("a", &ring, bell)
  check(held.released && held.press?.code == 0x04, "a held key goes down once and comes up")
  check(!held.repeats.isEmpty && held.repeats.allSatisfy { $0.code == 0x04 && $0.character == 0x61 }
          && held.repeats.allSatisfy { $0.flags & InputEvent.isRepeat != 0 && $0.ax == 0x61 }, "it repeats while held, flagged, with its character")
  if let p = held.press, let first = held.repeats.first {
    check(first.time - p.time >= 500_000_000, "no repeat comes before the 500 ms delay")
  } else {
    check(false, "the repeats have times")
  }
  let sent = keyboard().last ?? 0
  check(sent >= held.repeats.count, "Radharc counts the repeats it sent")
  check(!waitFor(&ring, bell, seconds: 2) { $0.kind == .keyDown } && keyboard().last == sent, "after the release nothing repeats")

  // Settings' delay and rate: 300 ms and 10 a second.
  func until(_ done: () -> Bool) -> Bool {
    let deadline = Clock.monotonic() + 60_000_000_000
    while !done() {
      if Clock.monotonic() > deadline { return false }
      sleep(until: Clock.monotonic() + 20_000_000)
    }
    return true
  }
  check(Settings.set(Settings.repeatDelay, .int(300), ns) && Settings.set(Settings.repeatRate, .int(10), ns), "the repeat's delay and rate set in Settings")
  check(until { keyboard().prefix(2) == [300, 10] }, "Radharc follows them")
  let slow = holdKey("b", &ring, bell)
  check(slow.released && !slow.repeats.isEmpty, "at 10 a second a held key repeats")
  if let p = slow.press, let first = slow.repeats.first {
    check(first.time - p.time >= 300_000_000, "none comes before the 300 ms delay")
  } else {
    check(false, "the slower repeats have times")
  }
  check(Settings.set(Settings.repeatDelay, .int(500), ns) && Settings.set(Settings.repeatRate, .int(30), ns), "the defaults set in Settings")
  check(until { keyboard().prefix(2) == [500, 30] }, "the defaults again")

  // The layout: the same key, another character. QEMU's `y` is the key at usage 0x1C; shift is held around the shifted ones.
  func typed(_ lines: [String], want: @escaping (InputEvent) -> Bool) -> InputEvent? {
    var got: InputEvent? = nil
    for l in lines { print("qemu: \(l)") }
    _ = waitFor(&ring, bell, seconds: 20) { e in
      guard e.kind == .keyDown, e.flags & InputEvent.isRepeat == 0, want(e) else { return false }
      got = e
      return true
    }
    _ = waitFor(&ring, bell, seconds: 1) { _ in false }
    return got
  }
  func layout(_ name: String) -> Bool {
    let status = Array(("keyboard " + name + " ").utf8)
    return Settings.set(Settings.layout, .string(name), ns)
      && until { Array((ns.readText("/svc/windows/status") ?? "").utf8).split(separator: 0x0A).contains { $0.starts(with: status) } }
  }
  let us = typed(["sendkey y"]) { $0.code == 0x1C }
  check(us?.character == 0x79 && us?.ax == 0x79, "US: the key at usage 0x1C gives y")
  check(layout("de"), "German chosen: Radharc is on it")
  let de = typed(["sendkey y"]) { $0.code == 0x1C }
  check(de?.character == 0x7A && de?.ax == 0x7A, "German: the same key gives z")
  check(layout("uk"), "British chosen")
  let pound = typed(["keydown shift", "sendkey 3", "keyup shift"]) { $0.code == 0x20 }
  check(pound?.ax == 0xA3, "British: shift-3 types the pound sign")
  check(layout("us"), "US chosen again")
  let back = typed(["keydown shift", "sendkey 3", "keyup shift"]) { $0.code == 0x20 }
  check(back?.ax == 0x23, "US: shift-3 types #")
}

/// The data volume (`\/data`) under Settings: a setting stored comes back, from the volume's attributes, and a watch on the folder hears of it.
func storeChecks(_ ns: Namespace) {
  guard hasVolume else { return skip(6) }
  check(Settings.set(Settings.repeatDelay, .int(300), ns), "a setting is stored on /data")
  var back = false
  if case .int(300) = Settings.value(Settings.repeatDelay, ns) { back = true }
  check(back, "and read back")
  // Radharc hears of it before the next is stored: until then its status holds the default, which is the next's value too.
  let deadline300 = Clock.monotonic() + 60_000_000_000
  func follows() -> Bool { holds(ns.readText("/svc/windows/status") ?? "", " repeat 300 ms ") }
  while !follows(), Clock.monotonic() < deadline300 { sleep(until: Clock.monotonic() + 20_000_000) }
  let followed = follows()
  if !followed { sayRepeat(ns, "Radharc has not followed the first setting") }
  check(followed, "Radharc follows it")
  guard var w = Settings.watch(ns) else { check(false, "a watch on the settings folder is made"); return }
  check(true, "a watch on the settings folder is made")
  check(Settings.set(Settings.repeatDelay, .int(500), ns), "the default is stored again")
  var heard = false
  let deadline = Clock.monotonic() + 10_000_000_000
  while !heard, let e = try? w.nextEvent(deadline: deadline) {
    if case .changed(let c) = e, Settings.touches(c, "Keyboard") { heard = true }
  }
  check(heard, "the watch hears of a setting changed")
  _ = consume w
}

/// Colour: a second image, half-transparent white, tagged straight, is blended over the solid layer in light; tags naming another
/// transfer or primaries are refused.
func colourChecks(_ ns: Namespace, _ window: inout RadharcIPC.WindowClient, seq: UInt64, size: (w: Int, h: Int)) {
  guard let second = addImage(&window, id: 2, width: 10, height: 10, fill: { _ in 0x80FF_FFFF }) else {
    check(false, "it adds a second image")
    return
  }
  check(true, "it adds a second image")
  func refused(_ id: UInt32 = 2, _ tag: RadharcIPC.PixelTag, _ want: RadharcIPC.WindowError) -> Bool {
    do throws(IPCError<RadharcIPC.WindowError>) {
      try window.tagImage(id: id, tag: tag)
      return false
    } catch {
      if case .remote(let e) = error { return e == want }
      return false
    }
  }
  check(refused(2, RadharcIPC.PixelTag(transfer: .pq), .transfer), "a tag of PQ is refused as its transfer")
  check(refused(2, RadharcIPC.PixelTag(primaries: .p3), .primaries), "a tag of P3 is refused as its primaries")
  check(refused(9, RadharcIPC.PixelTag(alpha: .straight), .noImage), "a tag of no image is refused")
  check((try? window.tagImage(id: 2, tag: RadharcIPC.PixelTag(alpha: .straight))) != nil, "it tags the image straight")
  try? second.fence.add(1)
  let all = RadharcIPC.Area(x: 0, y: 0, width: Int32(size.w), height: Int32(size.h))
  let blended = (try? window.present(
    seq: seq, width: UInt32(size.w), height: UInt32(size.h),
    layers: [RadharcIPC.Layer(image: 0, color: 0x0033_6699, area: all),
             RadharcIPC.Layer(image: 1, color: 0, area: RadharcIPC.Area(x: 10, y: 10, width: 40, height: 20)),
             RadharcIPC.Layer(image: 2, color: 0, area: RadharcIPC.Area(x: 60, y: 10, width: 10, height: 10))],
    damage: [], acquire: 1, number: 2)) != nil
  check(blended && waitFor(&window, seconds: 10) { e in
    if case .frame(let f) = e { return f.presented == 2 }
    return false
  }, "it presents the second image")
  // Half white's light over 0x336699's: 0xbfc7d4, where the bytes' blend would give 0x99b3cc.
  check(Light.over(straight: 0x80FF_FFFF, 0x33_6699) == 0xBF_C7D4 && pixel(ns, 165, 115, is: "bfc7d4"),
        "the image with alpha is blended over the layer beneath in light")
  _ = consume second
}

/// The pointer from where Radharc has it to (150, 160): over the window's content, at (50, 60) in it.
func pointerChecks(_ ns: Namespace, _ ring: inout InputConsumer, _ bell: Bell) {
  let pointer = statusNumbers(ns, "pointer")
  check(pointer.count == 2, "Radharc's status says where the pointer is")
  var over: InputEvent? = nil
  if pointer.count == 2, hasInput {
    print("qemu: mouse_move \(150 - pointer[0]) \(160 - pointer[1])")
    _ = waitFor(&ring, bell, seconds: 20) { e in
      guard e.kind == .pointerAbsolute else { return false }
      over = e
      return e.x == 50 && e.y == 60
    }
  }
  checkInput(over.map { $0.x == 50 && $0.y == 60 } == true, "the pointer over the window comes to it, in its content's coordinates")
  let after = ns.readText("/svc/windows/status") ?? ""
  checkInput(holds(after, "\nkeys ") && !holds(after, "\nkeys 0 "), "Radharc counts the keys it routed")
}

/// Polls `done` until it holds, for up to ten seconds.
func until(_ done: () -> Bool) -> Bool {
  let deadline = Clock.monotonic() + 10_000_000_000
  while !done() {
    if Clock.monotonic() > deadline { return false }
    sleep(until: Clock.monotonic() + 20_000_000)
  }
  return true
}

/// `rgb` (0xRRGGBB) as the prompt's dimming leaves it, as six hex digits.
func dimmed(_ rgb: UInt32) -> String {
  func d(_ v: UInt32) -> UInt32 { Light.encode(Light.decode(v) / 4) }
  return hex6(d(rgb >> 16 & 0xFF) << 16 | d(rgb >> 8 & 0xFF) << 8 | d(rgb & 0xFF))
}

/// The pointer moved to (x, y) and clicked, once the question has been up long enough for a click to land.
func click(_ ns: Namespace, _ x: Int, _ y: Int) -> Bool {
  guard hasInput else { return false }
  sleep(until: Clock.monotonic() + 700_000_000)
  let p = statusNumbers(ns, "pointer")
  guard p.count == 2 else { return false }
  print("qemu: mouse_move \(x - p[0]) \(y - p[1])")
  guard until({ statusNumbers(ns, "pointer") == [x, y] }) else { return false }
  let buttons = buttonsRouted(ns)
  print("qemu: mouse_button 1")
  sleep(until: Clock.monotonic() + 100_000_000)
  print("qemu: mouse_button 0")
  // Done once Radharc has routed the release too: what the release does (it raises the window) comes before whatever is next.
  return until { buttonsRouted(ns) >= buttons + 2 }
}

/// The button presses and releases Radharc has routed (the last number of its status's `keys` line).
func buttonsRouted(_ ns: Namespace) -> Int { statusNumbers(ns, "keys").last ?? 0 }

func center(_ r: Rect) -> (Int, Int) { (r.x + r.width / 2, r.y + r.height / 2) }

/// What an open of `prompt` has been answered.
func answer(_ file: inout NodeIPC.NodeClient) -> String {
  String(decoding: (try? file.read(offset: 0, max: 512)) ?? [], as: UTF8.self)
}

/// The trusted prompt and the capture service: a question asked on `prompt` waits, the desk as it was and the keys the window's, until
/// Super-Space or a click on it goes to it; then it is up over every window, black to `pixel`, the rest
/// dimmed, and no window hears a key; a click on Once answers it; one closed is withdrawn and the next shows; escape denies; a key's
/// fields are typed into it; and a capture channel gets the desk as the output presented it, and no frame while the prompt is up.
func promptChecks(_ ns: Namespace, screen: (width: Int, height: Int), _ ring: inout InputConsumer, _ bell: Bell) {
  func layout(_ entry: String, asker: String = "desktop-test") -> PromptLayout? {
    guard let q = try? PromptQuestion(parsing: Array(entry.utf8), id: 0, asker: asker) else { return nil }
    return PromptLayout(q, screenWidth: screen.width, screenHeight: screen.height)
  }
  func numbers(_ word: String) -> [Int] { statusNumbers(ns, word) }
  func queued(_ n: Int) -> Bool { until { numbers("prompts").first == n } }
  /// Super-Space, and the question on screen has the keys.
  func go() -> Bool {
    guard promptIs(ns, "waiting") else { return false }
    print("qemu: sendkey meta_l-spc")
    return promptIs(ns, "active")
  }
  /// The middle of the notice a question waits as.
  func notice(_ entry: String) -> (Int, Int)? {
    guard let q = try? PromptQuestion(parsing: Array(entry.utf8), id: 0, asker: "desktop-test") else { return nil }
    return center(PromptLayout(q, area: Rect(x: 0, y: 0, width: screen.width, height: screen.height), waiting: true).panel)
  }
  guard hasInput, hasVolume else { return promptShown(ns, notice("ask=confirm thing=desktop-test\n"), queued) }

  let confirm = "ask=confirm thing=desktop-test\n"
  guard let cl = layout(confirm), var asking = try? ns.open("/svc/windows/prompt") else {
    check(false, "a client granted it opens /svc/windows/prompt")
    return
  }
  // Capture: the desk as the output presented it, handed over, not copied. The grant is recorded, as an answered prompt leaves it.
  check(Grants.record("desktop-test", "capture", true, ns), "the capture grant is recorded")
  guard let captureCap = try? ns.connect("/svc/windows/capture") else {
    check(false, "a client granted it opens /svc/windows/capture")
    return
  }
  var c = RadharcIPC.CaptureClient(channel: captureCap)
  check(until { (ns.readText("/svc/windows/capturing") ?? "").utf8.elementsEqual("desktop-test\n".utf8) }, "`capturing` names the holder")
  /// The word of `frame` at (x, y), as 0xRRGGBB.
  func word(_ f: borrowing RadharcIPC.CaptureFrame, _ x: Int, _ y: Int) -> UInt32? {
    let bytes = UInt64(Int(f.stride) * Int(f.height))
    guard x < Int(f.width), y < Int(f.height), let m = try? Mapping(f.image, length: bytes, writable: false) else { return nil }
    return unsafe m.address.load(fromByteOffset: y * Int(f.stride) + x * 4, as: UInt32.self) & 0xFF_FFFF
  }
  var before: UInt64 = 0
  let outputs = (try? c.outputs()) ?? []
  check(outputs.count == 1 && outputs[0].x == 0, "capture lists the screen's output")
  if let o = outputs.first, let f = try? c.frame(output: o.index) {
    check(f.width == o.width && f.height == o.height && f.stride == f.width * 4, "a frame is the output's size")
    check(word(f, 20, 20) == 0x3F_5868 && word(f, 150, 180) == composedPixel(ns, 150, 180), "and holds what pixel reads: the desk and the window")
    before = f.serial
    check(f.serial > 0, "its serial counts the frames the output presented")
    check((try? Mapping(f.image, length: 4096, writable: true)) == nil, "a frame can't be written")
  } else {
    check(false, "capture gave the first frame")
  }
  check((try? asking.writeText(confirm)) != nil && queued(1), "a question asked is up")
  // It waits: the desk isn't dimmed, and a key is the window's.
  check(promptIs(ns, "waiting"), "it waits to be gone to")
  if let (nx, ny) = notice(confirm) {
    check(until { pixel(ns, nx, ny, is: "000000") }, "the notice is black to pixel")
    check(pixel(ns, 20, 20, is: "3f5868"), "the desk isn't dimmed")
  }
  print("qemu: sendkey b")
  check(waitFor(&ring, bell, seconds: 20) { $0.kind == .keyDown && $0.code == 0x05 }, "a key still goes to the window")
  print("qemu: sendkey meta_l-spc")
  var spaced = false
  check(waitFor(&ring, bell, seconds: 20) { e in
    if e.code == 0x2C && (e.kind == .keyDown || e.kind == .keyUp) { spaced = true }
    return e.kind == .lost
  } && promptIs(ns, "active"), "Super-Space goes to it, and the window is told that it holds nothing")
  check(!spaced, "and never hears the space")
  let (px, py) = center(cl.panel)
  if let o = outputs.first {
    // While the prompt is up there is no frame, though one asked for earlier is as it was.
    do throws(IPCError<RadharcIPC.CaptureError>) {
      _ = try c.frame(output: o.index)
      check(false, "no frame while the prompt is up")
    } catch {
      if case .remote(.secure) = error { check(true, "no frame while the prompt is up") } else { check(false, "no frame while the prompt is up") }
    }
  }
  check(pixel(ns, px, py, is: "000000"), "the prompt is black to pixel")
  check(until { pixel(ns, 20, 20, is: dimmed(0x3F_5868)) }, "the desk beneath it is dimmed, once it is drawn")
  check(cl.panel.contains(150, 180) || pixel(ns, 150, 180, is: dimmed(0x33_6699)), "and the window too")
  let keysBefore = numbers("keys").first ?? 0
  print("qemu: sendkey b")
  check(until { (numbers("keys").first ?? 0) > keysBefore }
          && !waitFor(&ring, bell, seconds: 1) { $0.kind == .keyDown || $0.kind == .keyUp },
        "while it is up, a key reaches no window")
  let (ox, oy) = center(cl.buttons[0])
  check(click(ns, ox, oy) && answer(&asking).utf8.elementsEqual("once\n".utf8), "a click on Once answers once")
  check(queued(0) && until { pixel(ns, 20, 20, is: "3f5868") }, "answered, it goes, and the desk is as it was")
  if let o = outputs.first {
    var served = false
    for _ in 0..<50 where !served {
      if let f = try? c.frame(output: o.index), f.serial > before, word(f, 20, 20) == 0x3F_5868 { served = true }
    }
    check(served, "once it is answered, a frame is served again, of the desk as it is")
  }
  _ = consume asking

  // Two asked: the first on screen; closed, it is withdrawn and the second shows; escape denies it.
  if var older = try? ns.open("/svc/windows/prompt"), var newer = try? ns.open("/svc/windows/prompt") {
    check((try? older.writeText(confirm)) != nil && (try? newer.writeText("ask=confirm thing=second\n")) != nil && queued(2), "questions queue")
    _ = consume older
    check(queued(1), "one closed is withdrawn")
    // A press on the one that waits goes to it, and answers nothing.
    if let (nx, ny) = notice("ask=confirm thing=second") {
      check(promptIs(ns, "waiting") && click(ns, nx, ny) && promptIs(ns, "active"), "a click on the second goes to it")
    }
    sleep(until: Clock.monotonic() + 700_000_000)
    print("qemu: sendkey esc")
    check(answer(&newer).utf8.elementsEqual("deny\n".utf8), "escape denies")
    _ = consume newer
  } else {
    check(false, "questions queue")
  }
  _ = queued(0)

  // A key typed into it: `jk`, tab, `hi`; return goes to its first button, and space presses it.
  let keyQuestion = "ask=key server=test user? !password?\n"
  if var typing = try? ns.open("/svc/windows/prompt"), (try? typing.writeText(keyQuestion)) != nil, queued(1), go() {
    sleep(until: Clock.monotonic() + 700_000_000)
    print("qemu: sendkey j k tab h i ret ret spc")
    check(answer(&typing).utf8.elementsEqual("once user=jk !password=hi\n".utf8), "a key's fields are typed into it")
    _ = consume typing
  } else {
    check(false, "a key's question is up")
  }
  _ = queued(0)
  check(numbers("prompts").count == 3 && numbers("prompts")[1] == 4, "status counts the questions asked")
  _ = consume c
}

/// Whether the question on screen comes to wait (`waiting`) or to have the keys (`active`).
func promptIs(_ ns: Namespace, _ word: String) -> Bool {
  until { holds(ns.readText("/svc/windows/status") ?? "", " " + word + "\nclip ") }
}

/// What the prompt shows with nobody to go to it: a question waits as a notice over the desk, and each goes when its asker lets it go.
func promptShown(_ ns: Namespace, _ notice: (Int, Int)?, _ queued: (Int) -> Bool) {
  skip(20)
  // (The scale's checks read whole frames through it: without a grant, opening it would wait for an answer.)
  if hasVolume { _ = Grants.record("desktop-test", "capture", true, ns) }
  let confirm = "ask=confirm thing=desktop-test\n"
  guard let (px, py) = notice, var older = try? ns.open("/svc/windows/prompt"), var newer = try? ns.open("/svc/windows/prompt") else {
    return check(false, "a client granted it opens /svc/windows/prompt")
  }
  check((try? older.writeText(confirm)) != nil && queued(1), "a question asked is up")
  check(promptIs(ns, "waiting"), "it waits to be gone to")
  check(until { pixel(ns, px, py, is: "000000") }, "the notice is black to pixel")
  check(pixel(ns, 20, 20, is: "3f5868"), "the desk isn't dimmed")
  check((try? newer.writeText("ask=confirm thing=second\n")) != nil && queued(2), "questions queue")
  _ = consume older
  check(queued(1), "one closed is withdrawn")
  _ = consume newer
  _ = queued(0)
  let asked = statusNumbers(ns, "prompts")
  check(asked.count == 3 && asked[1] == 2, "status counts the questions asked")
}

/// The clipboard: snarf's text and clip/new's entries committed when their channels close, read back by the focused window that has had a
/// key; refused once focus leaves, and when it comes back until a key.
func clipboardChecks(_ ns: Namespace, _ ring: inout InputConsumer, _ bell: Bell) {
  /// A stream is a channel a session reads from the start once: each read opens the node afresh, as a client does.
  func slurp(_ path: String) -> String? {
    guard var f = try? ns.open(path) else { return nil }
    let text = try? f.readText()
    _ = consume f
    return text
  }
  func numbers(_ word: String) -> [Int] { statusNumbers(ns, word) }
  func commits(_ n: Int) -> Bool { until { numbers("clip").first == n } }
  func put(_ path: String, _ text: String) -> Bool {
    guard var f = try? ns.open(path) else { return false }
    let wrote = (try? f.writeText(text)) != nil
    _ = consume f
    return wrote
  }
  func names() -> [String] { ((try? ns.list("/svc/windows/clip")) ?? []).map { $0.name } }
  func named(_ list: [String], _ want: [String]) -> Bool {
    list.count == want.count && zip(list, want).allSatisfy { $0.utf8.elementsEqual($1.utf8) }
  }
  let commitsBefore = numbers("clip").first ?? 0
  check(put("/svc/windows/snarf", "copied text") && commits(commitsBefore + 1), "a write of snarf is committed on close")
  checkInput(slurp("/svc/windows/snarf").map { holds($0, "copied text") } == true, "the focused window, given a key, reads snarf")
  let entry = "type=text/plain;charset=utf-8 length=4\nnew!type=image/x-test length=3\nabc"
  check(put("/svc/windows/clip/new", entry) && commits(commitsBefore + 2), "an entry written on clip/new is committed")
  checkInput(named(names(), ["new", "text.plain", "image.x-test"]), "clip lists the entry's representations")
  checkInput(slurp("/svc/windows/clip/image.x-test").map { holds($0, "abc") } == true
    && slurp("/svc/windows/snarf").map { holds($0, "new!") } == true, "they read back, snarf the text")
  check(!put("/svc/windows/clip/new", "type=nothing length=1\n") && numbers("clip").first == commitsBefore + 2,
        "an entry not well formed is refused")
  // Focus to another window, then back.
  func ids(_ keep: (String) -> Bool) -> [UInt32] {
    Array((ns.readText("/svc/windows/list") ?? "").utf8).split(separator: 0x0A)
      .filter { keep(String(decoding: $0, as: UTF8.self)) }
      .compactMap { $0.split(separator: 0x20).first.map { UInt32($0.reduce(0) { $0 * 10 + Int($1) - 0x30 }) } }
  }
  let others = ids { !holds($0, " desktop-test") }
  let mine = ids { holds($0, " desktop-test") }.first ?? 0
  if let other = others.first, let cap = try? ns.connect("/svc/windows/windows") {
    var windows = RadharcIPC.WindowsClient(channel: cap)
    check((try? windows.top(id: other)) != nil && slurp("/svc/windows/snarf") == nil && named(names(), ["new"]),
          "focus elsewhere, the clipboard is refused and clip lists only new")
    check((try? windows.top(id: mine)) != nil && slurp("/svc/windows/snarf") == nil, "focused again, refused until it has had input")
    print("qemu: sendkey c")
    _ = waitFor(&ring, bell, seconds: 20) { $0.kind == .keyDown && $0.code == 0x06 }
    checkInput(slurp("/svc/windows/snarf").map { holds($0, "new!") } == true, "given a key, it reads again")
    check((numbers("clip").dropFirst().first ?? 0) >= 2, "status counts the reads refused")
    _ = consume windows
  } else {
    check(false, "another window to focus")
  }
}

/// The theme: Platinum Indigo in force, its resolved form mapped, the desk in its colour; another loaded through ctl, heard on events and
/// drawn; one that isn't there refused. The resolved theme, for the scale's checks.
func themeChecks(_ ns: Namespace, screen: (width: Int, height: Int)) -> Theme? {
  let active = ns.readText("/svc/windows/theme/active") ?? ""
  check(holds(active, "theme platinum-indigo\nvariant none\n"), "Platinum Indigo is the theme in force")
  let listed = (try? ns.list("/svc/windows/theme/themes")) ?? []
  check(listed.contains { $0.name.utf8.elementsEqual("platinum-indigo".utf8) }
    && listed.contains { $0.name.utf8.elementsEqual("neon-tab".utf8) }, "the installed themes are listed")
  func resolved() -> Theme? {
    let memory: NodeIPC.Memory
    do throws(NamespaceError) { memory = try ns.memory("/svc/windows/theme/resolved", executable: false) } catch {
      print("desktop-test: theme/resolved: no memory: \(error.text)")
      return nil
    }
    guard let m = try? Mapping(memory.vmo, length: memory.size, writable: false) else {
      print("desktop-test: theme/resolved: can't map \(memory.size) bytes")
      return nil
    }
    let bytes = (0..<Int(memory.size)).map { unsafe m.address.load(fromByteOffset: $0, as: UInt8.self) }
    guard let wire = RadharcIPC.ResolvedTheme(decoding: bytes) else {
      print("desktop-test: theme/resolved: \(bytes.count) bytes aren't a theme")
      return nil
    }
    return Theme(wire)
  }
  let pi = resolved()
  check(pi.map { $0.color("desk") & 0xFF_FFFF == 0x3F_5868 && $0.title.utf8.elementsEqual("Platinum Indigo".utf8) } == true,
        "the resolved theme, mapped, is Platinum Indigo's")
  let (dx, dy) = (screen.width - 4, screen.height - 4)
  check(pixel(ns, dx, dy, is: "3f5868"), "the desk is Platinum Indigo's")
  var events = try? ns.open("/svc/windows/theme/events")
  check(events != nil, "theme/events opens")
  var ctl = try? ns.open("/svc/windows/theme/ctl")
  check((try? ctl?.writeText("load neon-tab\n")) != nil, "ctl loads Neon Tab")
  let heard = (try? events?.readText()) ?? ""
  check(holds(heard, "theme neon-tab variant none generation 2\n"), "events hears it")
  var redrawn = false
  for _ in 0..<500 where !redrawn {
    redrawn = pixel(ns, dx, dy, is: "0a0a12")
    if !redrawn { sleep(until: Clock.monotonic() + 20_000_000) }
  }
  check(redrawn, "the desk is redrawn in Neon Tab's")
  check(resolved().map { $0.name.utf8.elementsEqual("neon-tab".utf8) } == true, "resolved is Neon Tab's")
  check((try? ctl?.writeText("load nowhere\n")) == nil, "a theme that isn't there is refused")
  check(holds(ns.readText("/svc/windows/theme/ctl") ?? "", "no theme nowhere"), "ctl says why")
  check(holds((try? events?.readText()) ?? "", "refused nowhere: no theme nowhere\n"), "events hears the refusal")
  check(holds(ns.readText("/svc/windows/theme/active") ?? "", "theme neon-tab\n"), "the theme before stays")
  check((try? ctl?.writeText("load platinum-indigo\n")) != nil, "and Platinum Indigo again")
  // Every pixel of the desk and the window: the desk is redrawn before the window's area.
  redrawn = false
  for _ in 0..<500 where !redrawn {
    redrawn = pixel(ns, dx, dy, is: "3f5868") && pixel(ns, 20, 20, is: "3f5868")
      && pixel(ns, 150, 180, is: "336699") && pixel(ns, 110, 110, is: "ff0000") && pixel(ns, 120, 125, is: "00ff00")
    if !redrawn { sleep(until: Clock.monotonic() + 20_000_000) }
  }
  check(redrawn, "the desk and the window are Platinum Indigo's again")
  _ = consume ctl
  _ = consume events
  return pi
}

/// The area of the window titled `title` in the list: x, y, width, height.
func listedArea(_ ns: Namespace, _ title: String) -> [Int]? {
  let text = Array((ns.readText("/svc/windows/list") ?? "").utf8), want = Array(title.utf8)
  for slice in text.split(separator: 0x0A) {
    let line = Array(slice)
    guard line.count > want.count, Array(line.suffix(want.count)) == want, line[line.count - want.count - 1] == 0x20 else { continue }
    var numbers: [Int] = []
    var v = 0, digits = 0
    for b in line {
      if b >= 0x30 && b <= 0x39 { v = v * 10 + Int(b - 0x30); digits += 1 }
      else { if digits > 0 { numbers.append(v) }; v = 0; digits = 0 }
      if numbers.count == 5 { break }
    }
    if numbers.count >= 5 { return Array(numbers[1...4]) }
  }
  return nil
}

/// A UI scale other than 1: `ctl scale 150` and a window that asks to hear its scale. It is asked for in logical pixels (200 by 120), is
/// 300 by 180 pixels, hears 200 by 120 at 180/120 before its configure, opens in the middle of the screen, and its frame is at the scale.
func scaleChecks(_ ns: Namespace, _ compositor: inout RadharcIPC.CompositorClient, theme: Theme?, screen: (width: Int, height: Int)) {
  guard var scaleCtl = try? ns.open("/svc/windows/ctl"), let theme else {
    check(false, "the windows ctl and the theme")
    return
  }
  check((try? scaleCtl.writeText("scale 150\n")) != nil, "ctl sets the UI scale to 150%")
  check((try? scaleCtl.writeText("scale 99\n")) == nil && (try? scaleCtl.writeText("scale 7 150\n")) == nil,
        "a scale under 100% and an output that isn't there are refused")
  let said = ns.readText("/svc/windows/status") ?? ""
  check(holds(said, "\nscale 150%\n") && holds(said, " 150% set\n"), "status says the scale, and that it was set")
  guard let o = try? compositor.open(title: "scaled", width: 200, height: 120) else {
    check(false, "a window opens at 150%")
    return
  }
  var wcap: Handle?, input: Handle?, doorbell: Handle?
  let sfirst = o.take(window: &wcap, input: &input, doorbell: &doorbell)
  guard let wc = wcap else {
    check(false, "a window opens at 150%")
    return
  }
  var scaledWindow = RadharcIPC.WindowClient(channel: wc)
  check(sfirst.width == 300 && sfirst.height == 180, "a window asked for 200 by 120 is 300 by 180 pixels at 150%")
  try? scaledWindow.acceptScaling()
  var told: RadharcIPC.Scaling?
  check(waitFor(&scaledWindow, seconds: 10) { e in
    if case .scaling(let s) = e { told = s; return true }
    return false
  }, "the window hears its scale")
  check(told.map { $0.seq == sfirst.seq && $0.width == 200 && $0.height == 120 && $0.scale == 180 } == true,
        "its size in logical pixels and its scale, for its first configure")
  let at = listedArea(ns, "scaled") ?? []
  check(at.count == 4 && at[2] == 300 && at[3] == 180, "the list has it 300 by 180")
  // The frame-rate meter: asked for by the window's title, counted in `status`, refused for a window that isn't there, and taken away.
  check((try? scaleCtl.writeText("meter on scaled\n")) != nil && holds(ns.readText("/svc/windows/status") ?? "", "\nmeters 1\n"),
        "ctl meter shows a window's meter by its title, and status counts it")
  check((try? scaleCtl.writeText("meter on nowhere\n")) == nil && (try? scaleCtl.writeText("meter maybe scaled\n")) == nil,
        "a meter for a window that isn't there, or neither on nor off, is refused")
  check((try? scaleCtl.writeText("meter off scaled\n")) != nil && holds(ns.readText("/svc/windows/status") ?? "", "\nmeters 0\n"),
        "and ctl meter off takes it away")
  if at.count == 4 {
    let step = 24 * 3 / 2 + 8
    check(abs(at[0] + at[2] / 2 - screen.width / 2) <= 5 * step && abs(at[1] + at[3] / 2 - screen.height / 2) <= 5 * step,
          "it opened about the middle of the screen, not at a corner")
  }
  check((try? scaledWindow.place(x: 100, y: 100)) != nil, "it places itself")
  let whole = RadharcIPC.Area(x: 0, y: 0, width: 300, height: 180)
  check((try? scaledWindow.present(seq: sfirst.seq, width: 300, height: 180,
                                   layers: [RadharcIPC.Layer(image: 0, color: 0x00AA_4422, area: whole)], damage: [],
                                   acquire: 0, number: 1)) != nil, "it presents its 300 by 180")
  check(waitFor(&scaledWindow, seconds: 10) { e in
    if case .frame(let f) = e, f.presented == 1 { return true }
    return false
  }, "a frame for its present")
  var drawn = false
  for _ in 0..<1000 where !drawn {
    drawn = pixel(ns, 100, 100, is: "aa4422") && pixel(ns, 399, 279, is: "aa4422")
    if !drawn { sleep(until: Clock.monotonic() + 20_000_000) }
  }
  check(drawn, "its content is on the screen at 100, 100 to 399, 279")
  // The frame, at the scale: the border is 5 logical pixels, 8 device pixels, and the two outermost at the right and the bottom are the
  // theme's outline. Until a window's frame is painted (apart, on a thread of its own) Radharc draws a plain one, its whole border in the
  // outline, so the third ring is judged too: it is in the frame's own colour only once the theme's frame is there. Wait until everything
  // judged holds in one read.
  let outline = hex6(theme.color("outline") & 0xFF_FFFF)
  // Judged on whole frames, one at a time: a frame is taken after the present's frame event, so it holds what the window's present made, and
  // the three conditions are read from the same refresh. A frame that fails is replaced by the next one.
  let want = Int(outline, radix: 16).map { UInt32($0) } ?? 0
  let ground = theme.color("chrome") & 0xFF_FFFF
  let ink: UInt32 = 0xAA4422
  var right = false, ownBorder = false, bottom = false, desk = false
  var last: Snapshot?
  var tries = 0
  while tries < 200, hasVolume {  // (the capture service's grant is on the volume)
    if let f = snapshot(ns), f.serial != last?.serial {
      right = f.at(407, 150) == want && f.at(406, 150) == want && f.at(404, 150) == ground
      ownBorder = f.at(400, 150) != ink && f.at(407, 150) != ink
      bottom = f.at(200, 287) == want && f.at(200, 286) == want && f.at(200, 284) == ground
      desk = f.at(110, 20) == 0x3F_5868
      last = f
      if right && ownBorder && bottom && desk { break }
    }
    sleep(until: Clock.monotonic() + 50_000_000)
    tries += 1
  }
  if !(right && ownBorder && bottom && desk), let f = last {
    Log.write("athanor: desktop-test: the frame (serial \(f.serial)) has right \(String(f.at(407, 150), radix: 16)) \(String(f.at(406, 150), radix: 16)) \(String(f.at(404, 150), radix: 16)), border \(String(f.at(400, 150), radix: 16)), bottom \(String(f.at(200, 287), radix: 16)) \(String(f.at(200, 286), radix: 16)) \(String(f.at(200, 284), radix: 16)), desk \(String(f.at(110, 20), radix: 16)), wanted outline \(outline) on \(hex6(ground))\n")
  }
  checkVolume(right, "the right border's outline is 2 pixels at its outer edge, 8 pixels from the content, on the theme's frame")
  checkVolume(ownBorder, "the border is the frame's")
  checkVolume(bottom, "the bottom border's, the same, 8 pixels down")
  check(!pixel(ns, 99, 150, is: "aa4422") && !pixel(ns, 100 - 8, 150, is: "aa4422"), "the left border is the frame's")
  check(!pixel(ns, 110, 100 - 8 - 20, is: "3f5868"), "the tab is above the border")
  checkVolume(desk, "and the desk well above the tab")
  check((try? scaleCtl.writeText("scale auto\n")) != nil, "ctl gives the scale back to the output")
  check(holds(ns.readText("/svc/windows/status") ?? "", "\nscale auto\n"), "status says it is automatic")
  _ = try? scaleCtl.writeText("scale 100\n")  // as the checks have it
  _ = consume scaleCtl
  _ = consume scaledWindow
  withExtendedLifetime(input) {}
  withExtendedLifetime(doorbell) {}
}

/// The system log's window: the console program reads the kernel's ring, so its grid holds the boot's lines, and a line written now comes
/// to it; the window is listed beside this one.
func consoleChecks(_ ns: Namespace) {
  let status = ns.readText("/mnt/console/status") ?? ""
  check(holds(status, "grid ") && holds(status, "records "), "the system log's window serves its status")
  // (Its screen holds the last lines alone, which may be this test's own.)
  func records() -> Int {
    let line = Array((ns.readText("/mnt/console/status") ?? "").utf8).split(separator: 0x0A).first { $0.starts(with: "records ".utf8) } ?? []
    return line.dropFirst(8).prefix { $0 >= 0x30 && $0 <= 0x39 }.reduce(0) { $0 * 10 + Int($1) - 0x30 }
  }
  check(until { records() >= 100 }, "the system log has read the boot's lines")
  Log.write("athanor: desktop-test: system-log probe\n")
  check(until { holds(ns.readText("/mnt/console/screen") ?? "", "system-log probe") }, "a line logged now comes to the system log")
  check(holds(ns.readText("/svc/windows/list") ?? "", "System log"), "the system log is a window of Radharc's")
}


/// One complete frame as the output presented it, taken through the capture service (the grant is recorded by the prompt's checks): its
/// pixels are those of a single refresh, so a judgement on it never mixes two frames.
final class Snapshot {
  let mapping: Mapping
  let width: Int, height: Int, stride: Int
  let serial: UInt64
  init(mapping: consuming Mapping, width: Int, height: Int, stride: Int, serial: UInt64) {
    self.mapping = mapping; self.width = width; self.height = height; self.stride = stride; self.serial = serial
  }
  /// The pixel at (x, y) as 0xRRGGBB.
  func at(_ x: Int, _ y: Int) -> UInt32 {
    guard x >= 0, y >= 0, x < width, y < height else { return 0xFFFF_FFFF }
    return unsafe mapping.address.load(fromByteOffset: y * stride + x * 4, as: UInt32.self) & 0xFF_FFFF
  }
}

func snapshot(_ ns: Namespace) -> Snapshot? {
  guard let cap = try? ns.connect("/svc/windows/capture") else { return nil }
  var c = RadharcIPC.CaptureClient(channel: cap)
  guard let o = (try? c.outputs())?.first, let f = try? c.frame(output: o.index),
    let m = try? Mapping(f.image, length: UInt64(Int(f.stride) * Int(f.height)), writable: false)
  else { return nil }
  return Snapshot(mapping: m, width: Int(f.width), height: Int(f.height), stride: Int(f.stride), serial: f.serial)
}

/// A restarted service (the launcher's `flaky`, restart on-failure): the same mount reads the new instance, whose epoch is the next, and the
/// old session's badge is refused by it rather than taken for one of its own.
func restartChecks(_ ns: Namespace) {
  func epoch() -> Int? {
    guard let t = ns.readText("/mnt/flaky/epoch") else { return nil }
    var n = 0
    for b in t.utf8 { if b >= 0x30 && b <= 0x39 { n = n * 10 + Int(b - 0x30) } }
    return n
  }
  let first = epoch()
  check(first != nil && first! > 0, "the service answers, with its epoch")
  check(ns.writeText("/mnt/flaky/die", "now"), "it is told to end")
  var second: Int? = nil
  let deadline = Clock.monotonic() + 60_000_000_000
  while Clock.monotonic() < deadline {
    if let e = epoch(), e != first { second = e; break }
    sleep(until: Clock.monotonic() + 50_000_000)
  }
  check(second != nil && second! == first! + 1, "the same mount reaches the restarted service: the next epoch")
  // The launcher's own tree: its status names the service and how often it restarted, and `ctl kill` ends one, to be restarted again. The service
  // answers before the launcher, which waits for that answer, calls it running.
  var status = ""
  let listed = until {
    status = ns.readText("/svc/launcher/status") ?? ""
    return holds(status, "flaky running restarts \((second ?? 1) - 1)\n") && holds(status, "windows running restarts 0\n")
  }
  if !listed { print("desktop-test: the launcher's status:\n\(status)") }
  check(listed, "the launcher's status lists each service, its state and its restarts")
  check(ns.writeText("/svc/launcher/ctl", "kill flaky"), "ctl kills a service")
  var third: Int? = nil
  let again = Clock.monotonic() + 60_000_000_000
  while Clock.monotonic() < again {
    if let e = epoch(), e != second { third = e; break }
    sleep(until: Clock.monotonic() + 50_000_000)
  }
  check(third != nil && third! == (second ?? 0) + 1, "and it is restarted: the next epoch again")
  check(!ns.writeText("/svc/launcher/ctl", "kill nothing"), "a service the launcher doesn't have is refused")
  // A service ended too often is left failed, and its callers are refused rather than left waiting: kill it until it is.
  var failed = false, restarts = second ?? 1
  for _ in 0..<8 where !failed {
    _ = ns.writeText("/svc/launcher/ctl", "kill flaky")
    restarts += 1
    let next = "flaky running restarts \(restarts)\n"
    _ = until {
      let status = ns.readText("/svc/launcher/status") ?? ""
      return holds(status, next) || holds(status, "flaky failed ")
    }
    failed = holds(ns.readText("/svc/launcher/status") ?? "", "flaky failed ")
  }
  check(failed, "a service ended five times within a window is left failed")
  check(ns.readText("/mnt/flaky/epoch") == nil, "and a call to it is refused, not left waiting")
}
