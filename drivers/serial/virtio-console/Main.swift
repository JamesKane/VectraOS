// SPDX-License-Identifier: BSD-3-Clause

// bin/virtio-console: the driver host for a virtio console (lib/): the byte
// link to the host that QEMU's `virtconsole` gives a chardev. It serves the
// link as `data`, which devmgr mounts at /dev/serial<n>: a read waits for
// bytes from the host, a write returns once the device has taken them. The
// device is polled, every millisecond.
// Its tree: `data`, and `status`.

import DriverHost
import IPC
import Node
import Sys

/// What came and nobody has read yet.
final class Incoming: @unchecked Sendable {
  /// Past this the device's buffers stay full, and the host waits.
  static let most = 1 << 20
  let bytes = Locked<[UInt8]>([])

  var full: Bool { bytes.withLock { $0.count >= Self.most } }

  func add(_ more: [UInt8]) { bytes.withLock { $0 += more } }

  func take(_ max: Int) -> [UInt8]? {
    bytes.withLock { b in
      if b.isEmpty { return nil }
      if b.count <= max {
        let all = b
        b = []
        return all
      }
      let out = Array(b[0..<max])
      b.removeFirst(max)
      return out
    }
  }
}

@main struct VirtioConsoleDriver {
  static func main() {
    let start = Startup.current
    var resources = DeviceResources(take: { start.take($0)?.release() })
    let console: VirtioConsole
    do throws(Status) { console = try VirtioConsole(&resources) } catch { Process.fail("the device wouldn't start: \(error.rawValue)") }
    let incoming = Incoming()
    do throws(Status) {
      let dispatcher = try IPCDispatcher()
      let tree = NodeTree(dispatcher: dispatcher)
      let data = tree.stream("data", NodeStream(
        take: { incoming.take(Int($0)) },
        write: { (bytes: [UInt8]) throws(NodeError) -> UInt32 in
          var at = 0
          while at < bytes.count {
            let n = min(VirtioConsole.most, bytes.count - at)
            do throws(Status) { try console.send(Array(bytes[at..<(at + n)])) } catch { throw .io }
            at += n
          }
          return UInt32(bytes.count)
        }))
      tree.text("status", read: { "received \(console.received)\nsent \(console.sent)\n" })
      _ = try Thread.spawn {
        while true {
          let more = incoming.full ? [] : console.receive()
          if more.isEmpty {
            sleep(until: Clock.monotonic() + 1_000_000)
          } else {
            incoming.add(more)
            tree.ready(data)
          }
        }
      }.release()
      guard let export = start.export() else { Process.fail("no export") }
      print("virtio-console: polled")
      try tree.serve(export)
      try dispatcher.run()
    } catch {
      Process.fail("can't serve: \(error.rawValue)")
    }
    _ = consume resources
  }
}
