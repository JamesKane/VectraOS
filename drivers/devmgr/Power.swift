// SPDX-License-Identifier: BSD-3-Clause

// A platform device's power (D170): one whose driver's record says
// `power-up graph` has its device turned on before its host starts, in its
// links' order (DevMgr's PowerOrder.swift), each step by what owns it: the
// SCMI agent's `ctl`, a clock or reset controller's driver's, or ACPI's
// power resources and a word of the record's, which are devmgr's own. And
// its resets, pulsed once its host has ended, stop it. devmgr's `ctl` turns
// such a device off and on again (`power DEVICE off`): its host ended and
// the steps undone, last first; then the steps run and its host started.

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
      let resources = try devicePowerResources(&ns, d, host: host).resources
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

  /// What `path`'s driver reads at `/dev/acpi/power`, evaluated now.
  func powerState(_ path: String) -> String {
    lock.withLock {
      guard let d = ns.lookup(Array(path.utf8)) else { return "unknown" }
      return devicePowerState(&ns, d, host: host)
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
  /// Whether a transition `ctl` asked for is under way: one at a time.
  let busy = Locked(false)
  /// What tells a host to stop its device before its power goes.
  var notices: Notices?
  /// Told of a device turned off or on: its service, and its state.
  var changed: (@Sendable (String, String) -> Void)?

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

  /// Cuts the power of `service`'s device, its host gone, as the machine
  /// stops: whether it is off. False where devmgr has no power of its to cut.
  func cut(_ service: String) -> Bool {
    guard let d = devices.withLock({ list in list.first { same($0.service, service) } }) else { return false }
    if same(d.state, "off") { return true }
    guard !d.steps.isEmpty, !busy.withLock({ let was = $0; $0 = true; return was }) else { return false }
    var one = PowerController(now: { Clock.monotonic() })
    one.devices = [d]
    let off = one.powerDown(0, Actuator(power: self, path: d.path), supplies: NoSupplies(), host: Host(launcher: launcher, notices: nil))
    let after = one.devices[0]
    devices.withLock { list in for i in list.indices where same(list[i].service, service) { list[i] = after } }
    busy.withLock { $0 = false }
    print("devmgr: \(service): power \(after.state), \(after.last)" + (after.detail.isEmpty ? "" : ": " + after.detail))
    return off
  }

  /// The services the devices are powered and reset through.
  func providers() -> [String] {
    var out: [String] = []
    for d in devices.withLock({ $0 }) {
      for step in d.steps {
        switch PowerOrder.off(step).target {
        case .provider(let s): out.append(s)
        case .scmi: if let a = agent.withLock({ $0 }) { out.append(a) }
        default: break
        }
      }
    }
    return out
  }

  /// A device's driver host, for the controller.
  struct Host: HostControl {
    let launcher: Launcher
    let notices: Notices?

    func endHost(_ service: String) {
      if let notices, notices.ask(service), notices.answer(service, deadline: Clock.monotonic() + PowerOrder.deadline) == .late {
        Log.warning("devmgr: \(service) didn't stop its device in time")
      }
      _ = try? launcher.end(service)
    }

    /// Started again: whether it answers, given 15 s to probe its device.
    func startHost(_ service: String) -> Bool {
      do throws(LaunchError) { try launcher.restart(service) } catch { return false }
      let deadline = Clock.monotonic() + 15_000_000_000
      while Clock.monotonic() < deadline {
        guard let state = launcher.state(of: service) else { return false }
        if same(state, "running") { return true }
        if state.utf8.starts(with: "failed".utf8) { return false }
        sleep(until: Clock.monotonic() + 20_000_000)
      }
      return false
    }
  }

  /// `power DEVICE off|on`, DEVICE a service or its ACPI path: begun, on a
  /// thread of its own, since the host's start and end call devmgr back.
  func transition(_ command: PowerCommand) throws(NodeError) {
    let name: String, on: Bool
    switch command {
    case .on(let n): (name, on) = (n, true)
    case .off(let n): (name, on) = (n, false)
    }
    guard let device = devices.withLock({ list in list.first { same($0.service, name) || same($0.path, name) } }) else { throw .notFound }
    guard !busy.withLock({ let was = $0; $0 = true; return was }) else { throw .denied }
    let run: @Sendable () -> Void = { [self] in
      var one = PowerController(now: { Clock.monotonic() })
      one.devices = [device]
      let actuator = Actuator(power: self, path: device.path), host = Host(launcher: launcher, notices: notices)
      // Until it is off the device is told as `on`, so that its host's end
      // resets it (`stop`) before its power is cut.
      _ = on ? one.restore(0, actuator, supplies: NoSupplies(), host: host) : one.powerDown(0, actuator, supplies: NoSupplies(), host: host)
      let after = one.devices[0]
      devices.withLock { list in for i in list.indices where same(list[i].service, after.service) { list[i] = after } }
      changed?(after.service, same(after.state, "on") ? "running" : same(after.state, "off") ? "powered off" : "failed: power")
      print("devmgr: \(after.service): power \(after.state)" + (after.last.isEmpty ? "" : ", " + after.last) + (after.detail.isEmpty ? "" : ": " + after.detail))
      busy.withLock { $0 = false }
    }
    guard let thread = try? Thread.spawn(run) else {
      busy.withLock { $0 = false }
      throw .io
    }
    _ = thread.release()
  }

  /// devmgr's `power`: a line a device.
  var text: String {
    var one = PowerController(now: { 0 })
    one.devices = devices.withLock { $0 }
    return one.text
  }
}
