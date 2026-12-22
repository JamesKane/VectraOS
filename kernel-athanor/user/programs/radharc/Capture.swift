// `capture`: the screen as the user sees it, a frame an output, each the composed desk as it was last presented, handed over read only.
// A gated service, as `shortcuts` is: a client the user allowed gets it (a recorded grant, one given this session, or an answer on the
// prompt, which holds the channel meanwhile), and revoking the grant in Settings closes its channel. No frame
// is served while a trusted surface is up. The boot framebuffer holds no image of ours to hand over, so a frame is the composed desk copied
// into pages of their own, mapped read only for the client.

import IPC
import NdbFile
import Node
import Radharc
import Settings
import Sys

/// The frames one channel may take: Radharc can't see when a holder lets go of one, so a channel has a few.
let captureFramesPerChannel = 8

/// A channel's count, shared with its server.
final class CaptureTally: @unchecked Sendable {
  var taken = 0
}

struct CaptureSession: RadharcIPC.CaptureHandler {
  let state: State
  let tally: CaptureTally
  let end: OnGone

  func outputs() -> [RadharcIPC.CaptureOutput] {
    state.lock.withLock {
      [RadharcIPC.CaptureOutput(index: 0, x: 0, width: UInt32(state.scene.width), height: UInt32(state.scene.height))]
    }
  }

  func frame(output: UInt32) throws(RadharcIPC.CaptureError) -> RadharcIPC.CaptureFrame {
    let taken = state.lock.withLock { () -> Result<(image: UInt64, width: Int, height: Int, serial: UInt64), RadharcIPC.CaptureError> in
      guard tally.taken < captureFramesPerChannel else { return .failure(.busy) }
      let r = state.copyFrame(output: output)
      if case .success = r {
        tally.taken += 1
        state.captured += 1
      }
      return r
    }
    switch taken {
    case .success(let f):
      let (image, width, height, serial) = (f.image, f.width, f.height, f.serial)
      return RadharcIPC.CaptureFrame(image: Handle(raw: image), width: UInt32(width), height: UInt32(height), stride: UInt32(width * 4), serial: serial)
    case .failure(let why):
      throw why
    }
  }
}

extension State {
  /// The composed desk copied into pages of their own, handed over read only. Under the lock.
  func copyFrame(output: UInt32) -> Result<(image: UInt64, width: Int, height: Int, serial: UInt64), RadharcIPC.CaptureError> {
    guard output == 0 else { return .failure(.invalid) }
    guard shadowSecurity.mayRead(trusted: trusted) else { return .failure(.secure) }
    guard frames > 0 else { return .failure(.nothing) }
    let width = scene.width, height = scene.height
    let bytes = UInt64(width * height * 4)
    guard let memory = try? Memory.create(pages: (bytes + 4095) / 4096), let map = try? Mapping(memory, length: bytes),
      let given = try? memory.duplicate(Rights.mapRead | Rights.grant)
    else { return .failure(.invalid) }
    unsafe map.address.copyMemory(from: shadow, byteCount: Int(bytes))
    return .success((given.release(), width, height, UInt64(frames)))
  }
}

/// Serves `capture` on channel `raw` for `client` (off the lock).
func serveCapture(_ raw: UInt64, _ client: String, recorded: Bool, _ state: State) {
  let key = state.lock.withLock { () -> UInt64 in
    state.nextSubscriber += 1
    return state.nextSubscriber
  }
  let end = OnGone {
    state.lock.withLock {
      state.desk.captors.removeAll { $0.key == key }
      state.noteCapturing()
    }
  }
  let server = RadharcIPC.CaptureServer(channel: Handle(raw: raw),
                                        impl: CaptureSession(state: state, tally: CaptureTally(), end: end))
  // Held before the server is live (server 0 until it is), so that `end` of a client that closes at once removes it.
  state.lock.withLock {
    state.desk.captors.append((key, 0, client, recorded))
    state.noteCapturing()
  }
  guard let id = try? state.dispatcher.add(server) else {
    state.lock.withLock {
      state.desk.captors.removeAll { $0.key == key }
      state.noteCapturing()
    }
    return
  }
  print("radharc: \(client) holds capture")
  state.lock.withLock {
    if let i = state.desk.captors.firstIndex(where: { $0.key == key }) { state.desk.captors[i].server = id }
  }
}
