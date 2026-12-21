// `capture`: the screen as the user sees it, a frame an output, each the composed desk as it was last presented, handed over read only.
// A gated service, as `shortcuts` is: a session the user allowed gets it (a recorded grant, one given this session, or an answer on the
// prompt, which holds the session's calls meanwhile: they are `denied` until then), and revoking the grant in Settings ends it. No frame
// is served while a trusted surface is up. The boot framebuffer holds no image of ours to hand over, so a frame is the composed desk copied
// into pages of their own, mapped read only for the client.

import IPC
import NdbFile
import Node
import Radharc
import Settings
import Sys

/// The frames one session may take: Radharc can't see when a holder lets go of one, so a session has a few.
let captureFramesPerSession = 8

struct CaptureSession: RadharcIPC.CaptureHandler {
  let state: State

  func outputs() -> [RadharcIPC.CaptureOutput] {
    state.lock.withLock {
      [RadharcIPC.CaptureOutput(index: 0, x: 0, width: UInt32(state.scene.width), height: UInt32(state.scene.height))]
    }
  }

  func frame(output: UInt32) throws(RadharcIPC.CaptureError) -> RadharcIPC.CaptureFrame {
    let session = ipcCurrent.session
    let taken = state.lock.withLock { () -> Result<(image: UInt64, width: Int, height: Int, serial: UInt64), RadharcIPC.CaptureError> in
      guard let i = state.desk.captors.firstIndex(where: { $0.server == session }) else { return .failure(.denied) }
      guard state.desk.captureTaken[i] < captureFramesPerSession else { return .failure(.busy) }
      let r = state.copyFrame(output: output)
      if case .success = r {
        state.desk.captureTaken[i] += 1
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

/// A session attached at `capture`: served if the user allowed `client` it, refused if they recorded no, else asked on the prompt.
func captureAttached(_ state: State, session: UInt64, client: String, _ ns: Namespace) {
  let kept = Grants.recorded(client, "capture", ns)
  if kept == false {
    print("radharc: \(client) was refused capture")
    return
  }
  func hold(_ session: UInt64, _ recorded: Bool) {
    state.lock.withLock {
      state.desk.captors.append((key: session, server: session, client: client, recorded: recorded))
      state.desk.captureTaken.append(0)
      state.noteCapturing()
    }
    print("radharc: \(client) holds capture")
  }
  if kept == true { return hold(session, true) }
  let allowed = state.lock.withLock { () -> Bool in
    if state.desk.allowed(client, "capture") { return true }
    let entry = "ask=confirm \(rcPair("app", client)) service=capture answers=session,always\n"
    guard let q = try? PromptQuestion(parsing: Array(entry.utf8), id: state.scene.newPromptID(), asker: "radharc") else { return false }
    state.desk.asking.append(GatedAsk(id: q.id, client: client, service: "capture", raw: session, serve: hold))
    state.asked += 1
    state.scene.ask(q, now: Clock.monotonic())
    return false
  }
  if allowed { hold(session, false) } else { state.wake() }
}

/// A session at `capture` ended, or its grant was revoked: it holds nothing.
func captureEnded(_ state: State, session: UInt64) {
  state.lock.withLock {
    guard let i = state.desk.captors.firstIndex(where: { $0.server == session }) else { return }
    state.desk.captors.remove(at: i)
    state.desk.captureTaken.remove(at: i)
    state.noteCapturing()
  }
}
