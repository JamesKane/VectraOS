// SPDX-License-Identifier: BSD-3-Clause

// What devmgr binds next, and the numbers its devices take. Neither starts
// nor waits for anything: devmgr starts a host and tells these when it has
// answered or failed. Hosts are named by their places in bind order.

/// Which host is started when: at once, unless it waits for providers, and
/// then once each of those has answered or failed. There is no time limit.
public struct BindPlan {
  struct Step {
    let waits: [Int]
    var taken = false
    /// Whether it answered, once it has or can't.
    var outcome: Bool?
  }
  var steps: [Step] = []

  public init() {}

  /// Adds the next host in bind order and gives its place. It waits for
  /// those of `waits` that are before it: a cycle's are not waited for by
  /// its first.
  @discardableResult
  public mutating func add(waits: [Int]) -> Int {
    let id = steps.count
    var earlier: [Int] = []
    for w in waits where w >= 0 && w < id { earlier.append(w) }
    steps.append(Step(waits: earlier))
    return id
  }

  /// The first host not yet taken whose waits have all ended, with those of
  /// them that failed; it is taken.
  public mutating func take() -> (id: Int, failed: [Int])? {
    var i = 0
    while i < steps.count {
      if !steps[i].taken, steps[i].outcome == nil, waiting(i) == nil {
        steps[i].taken = true
        var failed: [Int] = []
        for w in steps[i].waits where steps[w].outcome == false { failed.append(w) }
        return (i, failed)
      }
      i += 1
    }
    return nil
  }

  /// Host `id` answered (`ok`), or failed, or isn't bound. The first word
  /// stands: false if it had ended already.
  @discardableResult
  public mutating func end(_ id: Int, ok: Bool) -> Bool {
    guard steps[id].outcome == nil else { return false }
    steps[id].outcome = ok
    return true
  }

  public func outcome(_ id: Int) -> Bool? { steps[id].outcome }

  /// The first provider host `id` still waits for.
  public func waiting(_ id: Int) -> Int? {
    for w in steps[id].waits where steps[w].outcome == nil { return w }
    return nil
  }

  /// Whether host `id` is neither started nor given up.
  public func held(_ id: Int) -> Bool { !steps[id].taken && steps[id].outcome == nil }

  public var count: Int { steps.count }

  /// How many hosts have neither answered nor failed, those still waiting
  /// for a provider among them.
  public var unanswered: Int {
    var n = 0
    for s in steps where s.outcome == nil { n += 1 }
    return n
  }

  /// Whether every host has answered or failed.
  public var ended: Bool {
    for s in steps where s.outcome == nil { return false }
    return true
  }
}

/// A kind of device name devmgr numbers: `net/ether0`, `dev/sdF0`.
public struct NumberFamily: Equatable, Sendable {
  /// The name without its number, which also says which count it takes.
  public let prefix: String
  /// What of the host's tree is mounted there: all of it where empty.
  public let subpath: String
  /// Whether the host takes a number only if its tree has `subpath`, or, for
  /// an `rtc`, the file of that name.
  public let probe: String

  public init(prefix: String, subpath: String = "", probe: String = "") {
    self.prefix = prefix
    self.subpath = subpath
    self.probe = probe
  }

  public static func == (a: NumberFamily, b: NumberFamily) -> Bool { same(a.prefix, b.prefix) }
}

extension DriverManifest {
  /// The names a driver's host may take, as its record says.
  public var numberFamilies: [NumberFamily] {
    var out: [NumberFamily] = []
    if same(deviceClass, "net") { out.append(NumberFamily(prefix: "net/ether", subpath: "ether", probe: "ether")) }
    if same(deviceClass, "audio") { out.append(NumberFamily(prefix: "dev/audio/", subpath: "audio", probe: "audio")) }
    if same(deviceClass, "video") { out.append(NumberFamily(prefix: "dev/video/")) }
    if same(deviceClass, "accel") { out.append(NumberFamily(prefix: "dev/accel/")) }
    if same(deviceClass, "display") { out.append(NumberFamily(prefix: "dev/display")) }
    if same(deviceClass, "gpu") { out.append(NumberFamily(prefix: "dev/gpu")) }
    if same(deviceClass, "serial") { out.append(NumberFamily(prefix: "dev/serial", subpath: "data", probe: "data")) }
    if same(deviceClass, "link") { out.append(NumberFamily(prefix: "dev/link")) }
    if rtc { out.append(NumberFamily(prefix: "dev/rtc", probe: "rtc")) }
    if !sdLetter.isEmpty { out.append(NumberFamily(prefix: "dev/sd" + sdLetter, subpath: "sd", probe: "sd")) }
    return out
  }
}

/// The numbers of each family, given in bind order however the hosts answer,
/// so a device's name doesn't change from one boot to the next. A host takes
/// its number once every host before it that may take one of the same family
/// has answered or failed; one that serves none takes none. A PCI host's
/// bus holds a place for the functions it will list, after every host of the
/// first bind, the buses in the order added.
public struct Numbering {
  struct Host {
    let id: Int
    let families: [NumberFamily]
    /// Which of `families` it serves, once it has answered or failed.
    var serves: [Bool]?
    var given: [Bool]
  }
  enum Slot {
    case host(Host)
    case bus(Int)
  }
  var slots: [Slot] = []

  /// A number a host has now taken.
  public struct Name: Equatable {
    public let id: Int
    public let family: NumberFamily
    public let number: Int
  }

  public init() {}

  public mutating func add(_ id: Int, _ families: [NumberFamily]) {
    slots.append(.host(Host(id: id, families: families, serves: nil, given: families.map { _ in false })))
  }

  /// PCI host `id`'s bus, not yet read.
  public mutating func addBus(_ id: Int) { slots.append(.bus(id)) }

  /// The PCI hosts whose buses hold a place still.
  public var buses: [Int] {
    var out: [Int] = []
    for s in slots { if case .bus(let id) = s { out.append(id) } }
    return out
  }

  /// PCI host `id`'s functions, in its place; none where it failed.
  public mutating func expand(bus id: Int, _ functions: [(id: Int, families: [NumberFamily])]) {
    var i = 0
    while i < slots.count {
      if case .bus(let b) = slots[i], b == id {
        var hosts: [Slot] = []
        for f in functions {
          hosts.append(.host(Host(id: f.id, families: f.families, serves: nil, given: f.families.map { _ in false })))
        }
        slots.replaceSubrange(i...i, with: hosts)
        return
      }
      i += 1
    }
  }

  /// Host `id` answered and serves those of its families `serves` says; a
  /// host that failed serves none.
  public mutating func answered(_ id: Int, serves: [Bool]) {
    var i = 0
    while i < slots.count {
      if case .host(var h) = slots[i], h.id == id, h.serves == nil {
        var s: [Bool] = []
        var j = 0
        while j < h.families.count {
          s.append(j < serves.count && serves[j])
          j += 1
        }
        h.serves = s
        slots[i] = .host(h)
      }
      i += 1
    }
  }

  /// The names that can be given now and weren't before.
  public mutating func take() -> [Name] {
    var out: [Name] = []
    var counts: [(family: NumberFamily, next: Int, held: Bool)] = []
    var i = 0
    while i < slots.count {
      // Nothing after a bus not yet read has a number: it may list more.
      guard case .host(var h) = slots[i] else { break }
      var j = 0
      while j < h.families.count {
        let family = h.families[j]
        var k = 0
        while k < counts.count && counts[k].family != family { k += 1 }
        if k == counts.count { counts.append((family, 0, false)) }
        if !counts[k].held {
          if let serves = h.serves {
            if serves[j] {
              if !h.given[j] {
                h.given[j] = true
                out.append(Name(id: h.id, family: family, number: counts[k].next))
              }
              counts[k].next += 1
            }
          } else {
            counts[k].held = true
          }
        }
        j += 1
      }
      slots[i] = .host(h)
      i += 1
    }
    return out
  }
}
