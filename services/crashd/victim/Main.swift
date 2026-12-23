// SPDX-License-Identifier: BSD-3-Clause

// bin/crash-victim (crash-victim(8), D191): a program that crashes on
// purpose, for the tests of crashd's records.
//
//   crash-victim null      a store to address 0x10, three calls deep
//   crash-victim jump      a call through a pointer to 0x20
//   crash-victim threads   a second thread spins, then `null`
//   crash-victim site N    a store to 0x10 from one of six places (N 1 to 6):
//                          six causes that crashd doesn't take for one
//   crash-victim memory    takes every free page, then touches a page of its
//                          own that has none yet
//   crash-victim ok        exits at once (the control)
//
// The calls are not inlined and the target is read from a variable, so the
// compiler can't see the fault: the record's backtrace has `outer`,
// `middle` and `inner`'s return addresses in this program's own text.

import Sys

nonisolated(unsafe) var target: UnsafeMutablePointer<UInt32>? = nil
nonisolated(unsafe) var jumpTarget: (@convention(thin) () -> Void)? = nil
nonisolated(unsafe) var sink: UInt32 = 0

@inline(never) func inner(_ x: UInt32) {
  if let target = unsafe target { unsafe target.pointee = x }
  sink &+= x
}

@inline(never) func middle(_ x: UInt32) {
  inner(x &+ 1)
  sink &+= 1
}

@inline(never) func outer(_ x: UInt32) {
  middle(x &+ 1)
  sink &+= 2
}

@inline(never) func site1() { if let t = unsafe target { unsafe t.pointee = 1 }; sink &+= 1 }
@inline(never) func site2() { if let t = unsafe target { unsafe t.pointee = 2 }; sink &+= 2 }
@inline(never) func site3() { if let t = unsafe target { unsafe t.pointee = 3 }; sink &+= 3 }
@inline(never) func site4() { if let t = unsafe target { unsafe t.pointee = 4 }; sink &+= 4 }
@inline(never) func site5() { if let t = unsafe target { unsafe t.pointee = 5 }; sink &+= 5 }
@inline(never) func site6() { if let t = unsafe target { unsafe t.pointee = 6 }; sink &+= 6 }

@inline(never) func jumpOuter() {
  if let f = jumpTarget { f() }
  sink &+= 3
}

/// Holds all the memory there is, in Memories that have their pages at
/// once, and then writes to one that gets them as they are touched.
@inline(never) func takeMemory() throws(Status) {
  let mine = try Memory.create(pages: 512)
  let at = try Memory.map(mine, length: 512 * 4096, Prot.read | Prot.write)
  var pages: UInt64 = 8192
  while pages > 0 {
    if let all = try? Memory.create(pages: pages, eager: true) { _ = all.release() } else { pages /= 2 }  // kept until this program ends
  }
  for i in 0..<512 as Range<UInt64> { store8(at + i * 4096, 1) }
}

@main struct CrashVictim {
  static func main() {
    let args = Array(Startup.current.args.dropFirst())
    let what = args.first ?? "null"
    // Bytewise: String's == needs Unicode tables, which programs on the device don't carry.
    func `is`(_ name: String) -> Bool { what.utf8.elementsEqual(name.utf8) }
    if `is`("null") {
      unsafe target = UnsafeMutablePointer<UInt32>(bitPattern: 0x10)
      outer(1)
    } else if `is`("jump") {
      jumpTarget = unsafe unsafeBitCast(UInt(0x20), to: (@convention(thin) () -> Void).self)
      jumpOuter()
    } else if `is`("threads") {
      guard (try? Thread.spawn { while true { sink &+= 1 } })?.release() != nil else { Process.fail("no thread") }
      sleep(until: Clock.monotonic() + 50_000_000)
      unsafe target = UnsafeMutablePointer<UInt32>(bitPattern: 0x10)
      outer(1)
    } else if `is`("site") {
      unsafe target = UnsafeMutablePointer<UInt32>(bitPattern: 0x10)
      let n = args.count > 1 ? args[1] : "1"
      func at(_ k: String) -> Bool { n.utf8.elementsEqual(k.utf8) }
      if at("1") {
        site1()
      } else if at("2") {
        site2()
      } else if at("3") {
        site3()
      } else if at("4") {
        site4()
      } else if at("5") {
        site5()
      } else {
        site6()
      }
    } else if `is`("memory") {
      do { try takeMemory() } catch { Process.fail("no memory to start with") }
    } else if `is`("ok") {
      // nothing: exits below
    } else {
      Process.fail("usage: crash-victim null|jump|threads|site N|memory|ok")
    }
    Process.exit(code: 0)
  }
}
