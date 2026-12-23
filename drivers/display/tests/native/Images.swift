// SPDX-License-Identifier: BSD-3-Clause

// display-test's checks of the display class itself, on a connection of its own beside Radharc's (display-device-display(5)): the
// images the driver makes, their limit and errors, and what is left of one after `detach`; and of a driver, then of Radharc,
// ending with images made.

import DisplayDevice
import IPC
import Node
import Sys

typealias Display = DisplayDeviceIPC

/// What a call refused, or nil if it didn't.
private func refusal(_ body: () throws(IPCError<Display.DisplayError>) -> Void) -> Display.DisplayError? {
  do throws(IPCError<Display.DisplayError>) {
    try body()
    return nil
  } catch {
    if case .remote(let e) = error { return e }
    return nil
  }
}

func imageChecks(_ ns: Namespace, _ gpu: String) {
  guard let channel = try? ns.connect("/dev/display0/display") else { return check(false, "a connection to the display driver") }
  var client = Display.DisplayClient(channel: channel)
  let before = numbers(ns, gpu, "images")
  func make(_ w: UInt32, _ h: UInt32) -> Display.DisplayError? {
    refusal { () throws(IPCError<Display.DisplayError>) in _ = try client.makeImage(width: w, height: h) }
  }
  check(make(0, 16) == .invalid && make(16, 0) == .invalid, "an image of no size is invalid")
  check(make(1 << 20, 16) == .invalid, "and one past the device's")
  if let mine = try? Memory.create(pages: 1) {
    var e: Display.DisplayError?
    do throws(IPCError<Display.DisplayError>) { _ = try client.attach(vmo: mine, width: 16, height: 16) } catch {
      if case .remote(let r) = error { e = r }
    }
    check(e == .unavailable, "a client's own memory is refused")
  }

  // An odd width: its rows are apart by the next multiple of 64 bytes.
  let w = 101, h = 40
  guard let made = try? client.makeImage(width: UInt32(w), height: UInt32(h)) else { return check(false, "an image is made") }
  let id = made.id, row = Int(made.rowBytes)
  check(row == 448, "its rows are a multiple of 64 bytes apart (\(row))")
  let memory = made.takeMemory()
  guard let map = try? Mapping(shared: memory, length: UInt64(row * h)) else { return check(false, "its Memory maps") }
  let p = unsafe map.address.assumingMemoryBound(to: UInt32.self)
  check(unsafe p[0] == 0 && p[row / 4 * h - 1] == 0, "its pixels start as zeros")
  for y in 0..<h { for x in 0..<w { unsafe p[y * row / 4 + x] = UInt32(y << 8 | x) } }
  check((try? client.present(output: 1, image: id, damage: [])) != nil, "drawn, it is presented on an output nobody holds")
  let e = refusal { () throws(IPCError<Display.DisplayError>) in try client.present(output: 0, image: id, damage: []) }
  check(e == .unavailable, "and not on Radharc's")

  var more: [UInt32] = []
  for _ in 0..<5 { if let m = try? client.makeImage(width: 16, height: 16) { more.append(m.id) } }
  check(more.count == 5 && make(16, 16) == .unavailable, "six images are made and a seventh is refused (\(more.count + 1))")
  check((numbers(ns, gpu, "images").first ?? 0) == (before.first ?? 0) + 6, "the driver counts them")
  if let last = more.popLast() { _ = try? client.detach(image: last) }
  if let again = try? client.makeImage(width: 16, height: 16) { more.append(again.id) }
  check(more.count == 5, "one let go makes room for another")

  for m in more { _ = try? client.detach(image: m) }
  _ = try? client.detach(image: id)
  check((numbers(ns, gpu, "images").first ?? -1) == (before.first ?? 0), "let go, none of them is left")
  check(unsafe p[(h - 1) * row / 4 + w - 1] == UInt32((h - 1) << 8 | (w - 1)), "the pages of one let go are still read through its handle")
  check((try? Mapping(shared: memory, length: UInt64(row * h))) != nil, "and mapped again")
  check(numbers(ns, gpu, "images").dropFirst(2).first == before.dropFirst(2).first, "and no request of the device failed")

  // A connection's end lets go of its images.
  do {
    guard let c = try? ns.connect("/dev/display0/display") else { return check(false, "a second connection") }
    var other = Display.DisplayClient(channel: c)
    check((try? other.makeImage(width: 64, height: 64)) != nil && (try? other.present(output: 1, image: 1, damage: [])) == nil,
          "a connection shows no image of another's")
  }
  check(within(10) { (numbers(ns, gpu, "images").first ?? -1) == (before.first ?? 0) }, "a connection's end lets go of its images")
}

/// The driver is ended while a window's frames are being presented; devmgr starts it again, and what Radharc is told next is on
/// the new driver's output. `present` presents the window in a colour, `shows` says whether the screen has it.
func driverEnds(_ ns: Namespace, _ gpu: String, present: (UInt32) -> Void, shows: (UInt32) -> Bool) {
  var service: [UInt8] = []
  for l in lines(ns, "/devmgr/hosts/status") where l.starts(with: Array("virtio-gpu-".utf8)) {
    service = Array(l.split(separator: 0x20).first ?? [])
  }
  let name = String(decoding: service, as: UTF8.self)
  check(!service.isEmpty, "devmgr runs the display driver as a service")
  for n in 0..<20 { present(n & 1 == 0 ? 0x11_2233 : 0x44_5566) }
  check(ns.writeText("/devmgr/hosts/ctl", "kill " + name + "\n"), "it is ended (\(name))")
  for n in 0..<20 { present(n & 1 == 0 ? 0x11_2233 : 0x44_5566) }
  check(within(20) { (numbers(ns, gpu, "images").first ?? 0) == 2 }, "started again, it has two images of Radharc's")
  present(0x22_AA_44)
  check(within(10) { shows(0x22_AA_44) }, "and Radharc's frames are on its output")
  check((numbers(ns, gpu, "images").dropFirst().first ?? 0) > 0, "flushed by it")
}

/// Radharc is ended as often as the launcher starts it again, and then stays down: the driver has none of its images.
func radharcEnds(_ ns: Namespace, _ gpu: String) {
  func failed() -> Bool { lines(ns, "/svc/launcher/status").contains { $0.starts(with: Array("windows failed ".utf8)) } }
  _ = within(60) {
    if failed() { return true }
    _ = ns.writeText("/svc/launcher/ctl", "kill windows\n")
    return false
  }
  check(failed(), "Radharc is ended for good")
  check(within(10) { (numbers(ns, gpu, "images").first ?? -1) == 0 }, "and the driver has no image left")
}
