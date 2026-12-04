// SPDX-License-Identifier: BSD-3-Clause

// What the accelerator class (D208) asks of the device behind it: a backend turns a model container (a `.vxm`) into
// a loaded model, pins a client's buffer for the device, and runs a job of a loaded model on buffers it is given the
// device addresses of. The class owns the sessions, the rings, the pools and the budget; the backend owns the
// hardware. The Zhouyi NPU's is `bin/zhouyi`'s; the tests' is a software one.

import Sys

/// What the class tells a client when a job or a load fails: a code (`AccelCode`) and a line of text.
public struct AccelError: Error, Equatable, Sendable {
  public let code: Int32
  public let text: String
  public init(_ code: Int32, _ text: String) {
    self.code = code
    self.text = text
  }
}

/// The class's error numbers: a completion's status, an `error` event's code.
public enum AccelCode {
  /// A slot the host refused: a buffer index outside the pool, a buffer the host holds, one named twice, one too small
  /// for its tensor.
  public static let badSlot: Int32 = 1
  /// A model the backend doesn't take.
  public static let unsupported: Int32 = 2
  /// The job did not end, or the device said it failed.
  public static let failed: Int32 = 3
  /// The job was aborted, or was queued when the session was aborted.
  public static let aborted: Int32 = 4
  /// The job did not end in the time it has.
  public static let timedOut: Int32 = 5
  /// The memory budget is spent.
  public static let budget: Int32 = 6
}

/// A tensor of a model, as the container describes it.
public struct TensorInfo: Equatable, Sendable {
  public var index: Int
  public var size: Int
  /// `s8`, `u8`, `s16`, ...
  public var dataType: String
  public var scaleBits: UInt32
  public var zeroPoint: Int32

  public init(index: Int, size: Int, dataType: String, scaleBits: UInt32, zeroPoint: Int32) {
    self.index = index
    self.size = size
    self.dataType = dataType
    self.scaleBits = scaleBits
    self.zeroPoint = zeroPoint
  }
}

/// A model container's bytes, mapped read only by the session for the length of `load`.
@safe public struct ModelImage {
  @unsafe public let base: UnsafeRawPointer
  public let count: Int

  @unsafe public init(base: UnsafeRawPointer, count: Int) {
    unsafe self.base = base
    self.count = count
  }
}

/// A flag a job's wait looks at: `abort` raises it.
public final class StopFlag: @unchecked Sendable {
  let lock = Lock()
  var raised = false
  public init() {}
  public func raise() { lock.withLock { raised = true } }
  public var isRaised: Bool { lock.withLock { raised } }
}

/// How a job ended.
public struct JobOutcome: Sendable {
  /// 0, or an `AccelCode`.
  public var status: Int32
  public var microseconds: Int64
  /// For the session's `error` event where it didn't end well.
  public var text: String

  public init(status: Int32, microseconds: Int64, text: String = "") {
    self.status = status
    self.microseconds = microseconds
    self.text = text
  }
}

/// A model the backend has loaded: its memory held, its chain built, ready to run on buffers of the client's.
public protocol AccelModel: AnyObject, Sendable {
  var inputs: [TensorInfo] { get }
  var outputs: [TensorInfo] { get }
  /// The device memory the load took, which the budget is charged.
  var bytes: Int { get }
  var loadMilliseconds: Int64 { get }
  /// Runs one job, the tensors at these device addresses (in the model's order), and waits for it to end. `stop` is
  /// looked at while it waits: raised, the job is aborted. One job at a time.
  func run(inputs: [UInt64], outputs: [UInt64], stop: StopFlag) -> JobOutcome
  /// Gives the model's memory back. Nothing runs on it.
  func release()
}

/// A client's buffer pinned for the device.
public struct PinnedBuffer: Sendable {
  public var token: UInt32
  /// The device address of its first byte; the buffer is contiguous there.
  public var base: UInt64
  public init(token: UInt32, base: UInt64) {
    self.token = token
    self.base = base
  }
}

public protocol AccelBackend: AnyObject, Sendable {
  /// `zhouyi`.
  var name: String { get }
  /// The unit's target, as the container names it (`X2_1204`).
  var target: String { get }
  var cores: Int { get }
  /// The artifact kinds it takes, as `caps` lists them (`vxm zhouyi X2_1204`).
  var kinds: [String] { get }
  /// The prefix of the backend's own budget names (`accel.zhouyi`).
  var budgetPrefix: String { get }
  /// Whether the device is up.
  var ready: Bool { get }
  /// Loads the model of a container. Refused with a reason where it isn't one the backend runs.
  func load(_ image: ModelImage) throws(AccelError) -> AccelModel
  /// Pins `vmo` (`size` bytes) for the device; nil where it can't be reached as one contiguous range.
  func pin(_ vmo: borrowing Handle, size: Int) -> PinnedBuffer?
  func unpin(_ token: UInt32)
}
