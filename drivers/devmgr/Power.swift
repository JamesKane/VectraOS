// SPDX-License-Identifier: BSD-3-Clause

// A platform device's power (D170): one whose driver's record says
// `power-up graph` has its device turned on before its host starts, in its
// links' order (DevMgr's PowerOrder.swift), each step by what owns it: the
// SCMI agent's `ctl`, a clock or reset controller's driver's, or ACPI's
// power resources and a word of the record's, which are devmgr's own. And
// its resets, pulsed once its host has ended, stop it.

import DevMgr
import Launch
import Node
import Sys
import TDACPI

extension ACPIState {
  /// Turns device `path` on or off: the power resources its `_PR0` names,
  /// and its `_DSD` power-supply's, then `_PS0`; or `_PS3` first, then the
  /// resources off. A resource not yet turned on by devmgr has its `_ON` run
  /// whatever its `_STA` says (firmware may have set the bit and left the
  /// rest undone); one it has, not again.
  func power(_ path: String, on: Bool) throws(ACPIError) {
    try lock.withLock { () throws(ACPIError) in
      guard let d = ns.lookup(Array(path.utf8)) else { throw ACPIError.notFound }
      var nodes = [d]
      for p in try ns.deviceProperties(d, host: host) where p.name.elementsEqual("power-supply".utf8) {
        nodes += ns.referencedNodes(p.value)
      }
      nodes += npuCoreDevices(&ns, d, host: host)
      var resources: [Int] = []
      for n in nodes { for r in try ns.powerResources(n, host: host) where !resources.contains(r) { resources.append(r) } }
      guard !resources.isEmpty else { throw ACPIError.notFound }
      if !on { _ = try ns.childValue(d, "_PS3", host: host) }
      for r in on ? resources : resources.reversed() {
        // Run for its first holder and cut after its last.
        var next = use
        let runs = on ? next.on(r, for: path) : next.off(r, for: path)
        if runs { _ = try ns.setPower(r, on: on, checkStatus: false, host: host) }
        use = next
      }
      if on { _ = try ns.childValue(d, "_PS0", host: host) }
    }
  }

  /// A word written through devmgr's own mapping (a record's `power-write`).
  func writeWord(_ address: UInt64, _ value: UInt32) -> Bool { lock.withLock { host.writeWord(address, value) } }
}

final class DevicePower: @unchecked Sendable {
  let launcher: Launcher
  let acpi: ACPIState?
  /// The SCMI agent's service, once it runs.
  let agent = Locked<String?>(nil)
  let devices = Locked<[PowerDevice]>([])

  init(_ launcher: Launcher, _ acpi: ACPIState?) {
    self.launcher = launcher
    self.acpi = acpi
  }

  /// What carries out a step for the device at `path`.
  struct Actuator: PowerActuator {
    let power: DevicePower
    let path: String

    func run(_ a: PowerAction) -> Bool {
      switch a.target {
      case .memory:
        var words: [String] = []
        for w in a.line.utf8.split(separator: 0x20) { words.append(String(decoding: w, as: UTF8.self)) }
        guard words.count == 3, let address = DriverIndex.wide(words[1]), let value = DriverIndex.wide(words[2]) else { return false }
        return power.acpi?.writeWord(address, UInt32(truncatingIfNeeded: value)) ?? false
      case .scmi:
        guard let service = power.agent.withLock({ $0 }) else { return false }
        return write(service, a.line)
      case .resource:
        do throws(ACPIError) { try power.acpi?.power(path, on: same(a.line, "on")) } catch { return false }
        return power.acpi != nil
      case .provider(let service): return write(service, a.line)
      }
    }

    func write(_ service: String, _ line: String) -> Bool {
      guard var tree = try? power.launcher.open(service) else { return false }
      return (try? tree.writeText(line + "\n", "ctl")) != nil
    }
  }

  /// Turns `service`'s device on, whose links' providers' services are
  /// `services`. What failed, or nil once it is on.
  func up(_ service: String, _ d: Device.ACPIDevice, _ driver: DriverManifest, services: [String]) -> String? {
    var device = PowerDevice(service: service, path: d.path,
                             steps: PowerOrder.steps(links: d.links, services: services, clocks: driver.powerClocks,
                                                     resets: driver.powerResets, powered: d.powered, writes: driver.powerWrites),
                             pulse: driver.resetPulse)
    let missing = PowerOrder.unserved(links: d.links, services: services)
    if missing.isEmpty {
      var one = PowerController(now: { Clock.monotonic() })
      one.devices = [device]
      _ = one.powerUp(0, Actuator(power: self, path: d.path))
      device = one.devices[0]
    } else {
      device.state = "failed"
      device.detail = "no driver serves"
      for m in missing { device.detail += " " + m }
    }
    let after = device
    devices.withLock { list in
      list.removeAll { same($0.service, service) }
      list.append(after)
    }
    return same(after.state, "on") ? nil : after.last + (after.detail.isEmpty ? "" : ": " + after.detail)
  }

  /// Pulses the resets of `service`'s device, which is on, its host gone:
  /// whether that stopped it. False for a device with none.
  func stop(_ service: String) -> Bool {
    guard let d = devices.withLock({ list in list.first { same($0.service, service) } }), same(d.state, "on") else { return false }
    let actuator = Actuator(power: self, path: d.path)
    var reset = false
    for step in d.steps {
      guard case .reset = step else { continue }
      guard actuator.run(PowerOrder.off(step)), actuator.run(PowerOrder.on(step, pulse: d.pulse)) else { return false }
      reset = true
    }
    return reset
  }

  /// devmgr's `power`: a line a device.
  var text: String {
    var one = PowerController(now: { 0 })
    one.devices = devices.withLock { $0 }
    return one.text
  }
}
