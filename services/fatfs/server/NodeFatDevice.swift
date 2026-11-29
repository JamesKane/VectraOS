// SPDX-License-Identifier: BSD-3-Clause

// A disk's partition as a FAT32 device (D186): fs/fat32's `FatDevice` over
// sd(3)'s `data` file, in whole sectors, flushed through its unit's `ctl`.
// Shared by the fatfs service and the installer (install(8)).

#if canImport(Fat32)
import Fat32
#endif
import IPC
import Node
import Sys

/// A partition's `data` over Node: whole sectors, in batches of up to
/// 32 pieces of `maxIO` bytes; its `flush` is the unit's.
/// The partition's channel and its unit's ctl, which a copy of the device shares.
final class DiskChannels: @unchecked Sendable {
  var client: NodeIPC.NodeClient
  var ctl: NodeIPC.NodeClient?
  init(_ client: consuming NodeIPC.NodeClient, ctl: consuming NodeIPC.NodeClient?) {
    self.client = client
    self.ctl = ctl
  }
}

struct NodeFatDevice: FatDevice {
  /// The most bytes one batch moves: a channel's message holds 64 KiB, with
  /// the operations' headers, and a read's reply and a write's request carry the bytes.
  static let batchBytes = 61440

  let channels: DiskChannels
  let sectorSize: Int
  let byteCount: UInt64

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
    channels = DiskChannels(client, ctl: control)
    self.sectorSize = sectorSize
  }

  mutating func read(at offset: UInt64, count: Int) throws(FatError) -> [UInt8] {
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
      do throws(NodeIPC.NodeClient.Failure) { results = try channels.client.run(ops).results } catch { throw .io }
      for (r, n) in zip(results, sizes) {
        guard case .data(let d) = r, d.count == n else { throw .io }
        out += d
      }
      at = a
      left = l
    }
    return out
  }

  mutating func write(at offset: UInt64, _ bytes: [UInt8]) throws(FatError) {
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
      do throws(NodeIPC.NodeClient.Failure) { results = try channels.client.run(ops).results } catch { throw .io }
      for (r, n) in zip(results, sizes) {
        guard case .wrote(let w) = r, Int(w) == n else { throw .io }
      }
      done = d
    }
  }

  /// The unit's `flush` (sd(3)): what was written and answered before it,
  /// made durable.
  mutating func flush() throws(FatError) {
    do throws(NodeIPC.NodeClient.Failure) {
      _ = try channels.ctl?.write(offset: 0, Array("flush".utf8))
    } catch {
      throw .io
    }
  }
}
