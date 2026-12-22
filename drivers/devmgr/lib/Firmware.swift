// SPDX-License-Identifier: BSD-3-Clause

// The machine as devmgr's AML interpreter sees it (M3h): `MachineHost` is
// TDACPI's host, its SystemMemory, SystemIO and PCI_Config regions reached
// through what ../native (over Athanor's leases) or ../host (the frozen Croi
// Sys, in the host's tests) gives, with the timer, sleeps and _OSI.

import PCI
import Sys
import TDACPI

/// TDACPI's host in devmgr: regions over the machine, the monotonic clock
/// as the Timer, _OSI as Windows claims it (OSInterfaces), and Debug,
/// Notify and Fatal kept as lines for devmgr's tree.
public final class MachineHost<Config: ConfigSpace>: ACPIHost, @unchecked Sendable {
  public typealias MemoryRead = (_ address: UInt64, _ width: Int) -> UInt64?
  public typealias MemoryWrite = (_ address: UInt64, _ width: Int, _ value: UInt64) -> Bool
  public typealias PortRead = (_ port: UInt16, _ width: Int) -> UInt32?
  public typealias PortWrite = (_ port: UInt16, _ width: Int, _ value: UInt32) -> Bool

  let readMemory: MemoryRead
  let writeMemory: MemoryWrite
  let readPort: PortRead?
  let writePort: PortWrite?
  let config: Config?
  let lock = Lock()
  var lines: [String] = []

  public init(readMemory: @escaping MemoryRead, writeMemory: @escaping MemoryWrite, readPort: PortRead?,
              writePort: PortWrite?, config: Config?)
  {
    self.readMemory = readMemory
    self.writeMemory = writeMemory
    self.readPort = readPort
    self.writePort = writePort
    self.config = config
  }

  /// Debug stores, notifications and fatal errors, in order.
  public var log: [String] { lock.withLock { lines } }

  func note(_ line: String) { lock.withLock { lines.append(line) } }

  public func supportsInterface(_ name: [UInt8]) -> Bool { OSInterfaces.claims(name) }
  public func sleep(milliseconds: UInt64) { Sys.sleep(until: Clock.monotonic() + Int64(milliseconds) * 1_000_000) }
  public func stall(microseconds: UInt64) {
    let end = Clock.monotonic() + Int64(microseconds) * 1000
    while Clock.monotonic() < end {}
  }
  public func notify(_ node: Int, _ value: UInt64) { note("notify \(node) \(value)") }
  public func timer() -> UInt64 { UInt64(Clock.monotonic() / 100) }
  public func debug(_ text: [UInt8]) { note("debug " + String(decoding: text, as: UTF8.self)) }
  public func fatal(type: UInt8, code: UInt32, argument: UInt64) { note("fatal \(type) \(code) \(argument)") }
  public func namespaceFull(_ nodes: Int) {
    Log.warning("devmgr: acpi: the namespace is full (\(nodes) objects): definitions fail from here")
  }

  /// A word written to system memory through the host's mapping (a
  /// record's `power-write`).
  public func writeWord(_ address: UInt64, _ value: UInt32) -> Bool { writeMemory(address, 4, UInt64(value)) }

  public func readRegion(_ access: RegionAccess) -> UInt64? {
    switch access.space {
    case 0: return readMemory(access.address, access.width)
    case 1:
      guard let readPort, access.address <= 0xFFFF, access.width <= 4 else { return nil }
      return readPort(UInt16(access.address), access.width).map { UInt64($0) }
    case 2:
      guard let config, let at = functionAddress(access), access.width <= 4 else { return nil }
      return UInt64(config.read(at, Int(access.address), width: access.width))
    default: return nil
    }
  }

  public func writeRegion(_ access: RegionAccess, _ value: UInt64) -> Bool {
    switch access.space {
    case 0: return writeMemory(access.address, access.width, value)
    case 1:
      guard let writePort, access.address <= 0xFFFF, access.width <= 4 else { return false }
      return writePort(UInt16(access.address), access.width, UInt32(truncatingIfNeeded: value))
    case 2:
      guard let config, let at = functionAddress(access), access.width <= 4 else { return false }
      config.write(at, Int(access.address), width: access.width, UInt32(truncatingIfNeeded: value))
      return true
    default: return false
    }
  }

  func functionAddress(_ access: RegionAccess) -> FunctionAddress? {
    guard let p = access.pci, access.address < 4096 else { return nil }
    return FunctionAddress(segment: p.segment, bus: p.bus, device: p.device, function: p.function)
  }
}

extension ACPIError {
  /// The case's name, for devmgr's tree (TDACPI keeps strings out; Embedded
  /// Swift can't print an enum).
  public var name: String {
    switch self {
    case .truncated: "truncated"
    case .badSignature: "bad signature"
    case .badChecksum: "bad checksum"
    case .missingTable: "missing table"
    case .malformed(let at): "malformed at \(at)"
    case .unknownOpcode(let op, let at): "unknown opcode \(op) at \(at)"
    case .tooDeep: "too deep"
    case .notFound: "not found"
    case .typeMismatch: "type mismatch"
    case .uninitialized: "uninitialized"
    case .divideByZero: "divide by zero"
    case .outOfBounds: "out of bounds"
    case .callTooDeep: "calls too deep"
    case .loopLimit: "loop limit"
    case .misplacedBreak: "misplaced break"
    case .unsupported: "unsupported (an unhandled region access)"
    case .mutexOrder: "mutex order"
    case .badResourceTemplate: "bad resource template"
    case .stepLimit: "step limit"
    case .tooLarge: "too large"
    case .tooManyObjects: "too many objects"
    case .recursive: "recursive"
    }
  }
}

