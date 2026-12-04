// SPDX-License-Identifier: BSD-3-Clause

// The kernel command line's `croi.log=` (D209): `croi.log=info,vpu=debug,kernel=trace`,
// a default level and a level for each component named. The launcher gives
// each program it starts the level the list names for it in `LOG`, which the
// floor reads at start; a level changes at a (re)start.
//
// Bytes throughout: Embedded Swift's String == and Character need the
// Unicode tables, which not every target has.

public enum LogSpec {
  /// The level names, lowest first: severity 0x10, 0x20, ... as log.h numbers them.
  public static let levels = ["trace", "debug", "info", "warning", "error"]

  /// A level's severity as log.h numbers it (TRACE 0x10 to ERROR 0x50).
  public static func severity(of level: String) -> UInt8? {
    for (i, name) in levels.enumerated() where same(Array(name.utf8), Array(level.utf8)) { return UInt8(0x10 + 0x10 * i) }
    return nil
  }

  /// The level `specs` (the values of the command line's `croi.log=` words,
  /// in order) give the program called `name`: the last item naming it, else
  /// the last bare level, else nil (the floor's default, INFO, applies). An
  /// item that is neither a level nor `component=level` with a level is ignored.
  public static func level(in specs: [String], for name: String) -> String? {
    let program = Array(name.utf8)
    var named: String?
    var fallback: String?
    for spec in specs {
      let bytes = Array(spec.utf8)
      var start = 0
      while start <= bytes.count {
        var end = start
        while end < bytes.count && bytes[end] != UInt8(ascii: ",") { end += 1 }
        let item = Array(bytes[start..<end])
        if let equals = item.firstIndex(of: UInt8(ascii: "=")) {
          if let level = known(Array(item[(equals + 1)...])), same(Array(item[..<equals]), program) { named = level }
        } else if let level = known(item) {
          fallback = level
        }
        start = end + 1
      }
    }
    return named ?? fallback
  }

  /// The level name `bytes` spell, or nil.
  static func known(_ bytes: [UInt8]) -> String? {
    for name in levels where same(Array(name.utf8), bytes) { return name }
    return nil
  }

  static func same(_ a: [UInt8], _ b: [UInt8]) -> Bool { a.elementsEqual(b) }
}
