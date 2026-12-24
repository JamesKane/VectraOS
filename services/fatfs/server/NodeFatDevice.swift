// SPDX-License-Identifier: BSD-3-Clause

// A disk's partition as a FAT32 device (D186): fs/fat32's `FatDevice` over
// sd(3)'s `data` file, in whole sectors, flushed through its unit's `ctl`.
// Over sd's client (`SdFile`), as fatfs and the installer (install(8)) have
// it, the disk's driver may end and be started again under the volume, and
// a read-only disk isn't written.

import Fat32
import IPC
import Node
import Sd
import Sys

/// The partition's channel and its unit's ctl, which a copy of the device shares.
final class DiskChannels: @unchecked Sendable {
  var client: NodeIPC.NodeClient
  var ctl: NodeIPC.NodeClient?
  init(_ client: consuming NodeIPC.NodeClient, ctl: consuming NodeIPC.NodeClient?) {
    self.client = client
    self.ctl = ctl
  }
}

/// A partition's `data` over Node: whole sectors, in batches of up to
/// 32 pieces of `maxIO` bytes; its `flush` is the unit's.
public struct NodeFatDevice: FatDevice {
  /// The most bytes one batch moves: a channel's message holds 64 KiB, with
  /// the operations' headers, and a read's reply and a write's request carry the bytes.
  static let batchBytes = 61440

  /// The partition by its channels, or as sd's client has it.
  let channels: DiskChannels?
  let file: SdFile?
  public let sectorSize: Int
  public let byteCount: UInt64
  /// The disk isn't to be written (known of an `SdFile`).
  public var readOnly: Bool { file?.readOnly ?? false }

  public init(_ file: SdFile) {
    self.file = file
    channels = nil
    sectorSize = file.sectorSize
    byteCount = file.size
  }

  init(_ channel: consuming Handle, ctl: consuming Handle?, sectorSize: Int) throws(FatError) {
    var client = NodeIPC.NodeClient(channel: channel)
    do throws(NodeIPC.NodeClient.Failure) {
      byteCount = try client.stat(fields: NodeIPC.Fields.size).size
    } catch {
      throw .io
    }
    let control: NodeIPC.NodeClient?
    switch consume ctl {
    case .some(let h): control = NodeIPC.NodeClient(channel: h)
    case .none: control = nil
    }
    file = nil
    channels = DiskChannels(client, ctl: control)
    self.sectorSize = sectorSize
  }

  public mutating func read(at offset: UInt64, count: Int) throws(FatError) -> [UInt8] {
    if let file {
      let got: [UInt8]
      do throws(NodeIPC.NodeError) { got = try file.read(at: offset, count: count) } catch { throw .io }
      guard got.count == count else { throw .io }
      return got
    }
    var out: [UInt8] = []
    out.reserveCapacity(count)
    var at = offset
    var left = count
    while left > 0 {
      var ops: [NodeIPC.Op] = []
      var sizes: [Int] = []
      var a = at, l = left, batched = 0
      while l > 0, ops.count < NodeIPC.maxOps, batched < Self.batchBytes {
        let n = min(l, NodeIPC.maxIO, Self.batchBytes - batched)
        ops.append(.read(offset: a, max: UInt32(n)))
        sizes.append(n)
        a += UInt64(n)
        l -= n
        batched += n
      }
      let results: [NodeIPC.Outcome]
      do throws(NodeIPC.NodeClient.Failure) { results = try channels!.client.run(ops).results } catch { throw .io }
      for (r, n) in zip(results, sizes) {
        guard case .data(let d) = r, d.count == n else { throw .io }
        out += d
      }
      at = a
      left = l
    }
    return out
  }

  public mutating func write(at offset: UInt64, _ bytes: [UInt8]) throws(FatError) {
    if let file {
      do throws(NodeIPC.NodeError) { try file.write(at: offset, bytes) } catch {
        throw error == .denied ? .readOnly : .io
      }
      return
    }
    var done = 0
    while done < bytes.count {
      var ops: [NodeIPC.Op] = []
      var sizes: [Int] = []
      var d = done, batched = 0
      while d < bytes.count, ops.count < NodeIPC.maxOps, batched < Self.batchBytes {
        let n = min(bytes.count - d, NodeIPC.maxIO, Self.batchBytes - batched)
        ops.append(.write(offset: offset + UInt64(d), data: Array(bytes[d..<(d + n)])))
        sizes.append(n)
        d += n
        batched += n
      }
      let results: [NodeIPC.Outcome]
      do throws(NodeIPC.NodeClient.Failure) { results = try channels!.client.run(ops).results } catch { throw .io }
      for (r, n) in zip(results, sizes) {
        guard case .wrote(let w) = r, Int(w) == n else { throw .io }
      }
      done = d
    }
  }

  /// The unit's `flush` (sd(3)): what was written and answered before it,
  /// made durable.
  public mutating func flush() throws(FatError) {
    if let file {
      do throws(NodeIPC.NodeError) { try file.flush() } catch { throw .io }
      return
    }
    do throws(NodeIPC.NodeClient.Failure) {
      _ = try channels!.ctl?.write(offset: 0, Array("flush".utf8))
    } catch {
      throw .io
    }
  }
}
