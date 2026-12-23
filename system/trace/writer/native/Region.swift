// SPDX-License-Identifier: BSD-3-Clause

// The trace region, natively (M3f): a Memory the process was started with
// (its startup block's `HandleType.traceRegion`), made and headed by
// whoever traces it (a TraceSession), which reads it back when the
// recording ends. This process only maps it and writes rings; the
// header says which categories are on. A thread's ring is found through
// its thread block (the floor's td_trace_thread_ring).

import Sys
import TraceFormat

extension Trace {
  static let startLock = Lock()

  /// Starts recording if the process was given a region. Called by the
  /// first trace name, so a program needn't call it. Returns whether
  /// recording.
  @discardableResult
  public static func startFromEnvironment() -> Bool {
    startLock.withLock { () -> Bool in
      if unsafe startAttempted { return unsafe region != nil }
      unsafe startAttempted = true
      guard let handle = Startup.current.take(HandleType.traceRegion) else { return false }
      return adopt(handle)
    }
  }

  /// Records into `region`, a region's Memory (the tracing process's own, from
  /// its TraceSession), unless recording already. Returns whether recording.
  @discardableResult
  public static func start(region memory: consuming Handle) -> Bool {
    startLock.lock()
    defer { startLock.unlock() }
    unsafe startAttempted = true
    if unsafe region != nil { return true }
    return adopt(memory)
  }

  /// Maps the region, for the process's life.
  static func adopt(_ memory: consuming Handle) -> Bool {
    guard let size = try? Memory.info(memory).pages << 12, size >= UInt64(TraceFormat.headerSize),
      let at = try? Memory.map(shared: memory, length: size, Prot.read | Prot.write),
      let p = unsafe UnsafeMutableRawPointer(bitPattern: UInt(at)),
      unsafe p.load(as: UInt32.self) == TraceFormat.regionMagic
    else { return false }
    unsafe region = unsafe p
    unsafe mask = unsafe p.load(fromByteOffset: TraceFormat.categories, as: UInt64.self)
    return true
  }

  /// Natively, a region comes only from the process's start: false.
  @discardableResult
  public static func start(path: String, categories: TraceCategory = .all, circular: Bool = false,
                           rings: Int = 64, recordsPerRing: Int = 1 << 15) -> Bool {
    false
  }
}
