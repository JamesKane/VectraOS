// SPDX-License-Identifier: BSD-3-Clause

// bin/vpu (vpu(3)): the video engine of the CIX Sky1 (CIXH3010, an Arm China
// Linlon Mali-V of four cores, linlon-vpu 00 to 03). devmgr starts it with the
// engine's top on: its clock, its power resource and its reset (the record's
// `power-up graph`, devmgr(8)). What is left to the driver, in order:
//
//   the RCSU's Q-channel clock gating, the identification, the usable cores
//   (the RCSU's harvest straps), each core's memory repair and the automatic
//   power-off straps (VPUPowerUp, lib/PowerUp.swift);
//   the firmware images' headers (/lib/firmware/cix/vpu/*.fwb);
//   a session of the H.264 decoder's firmware: its page tables (the engine's
//   own MMU, lib/MMU.swift), the firmware and the queues in pinned memory, the
//   boot messages, LSID 0 attached and scheduled, and the answers read until
//   the firmware has started on a core, runs and answers a ping (Boot.swift);
//   the session switched out, terminated and freed.
//
// A step that fails stops it there. Its tree is the video class's (video(3),
// drivers/video/lib): `caps`, `status` (each step and what it read, then the
// class's lines), `clone` and a directory for each session. A session is
// made and set up for the codecs of the firmware images found, takes an LSID
// by order, and is refused at `start`: no codec runs on the engine yet. The
// engine's one interrupt is not used yet: its LSID's interrupt register is
// polled.

import DriverHost
import IPC
import Node
import Sys

/// The firmware images the record names, under /lib/firmware (D164), and the one the handshake boots.
let imageNames = [
  "av1dec", "avs2dec", "avsdec", "h264dec", "h264enc", "hevcdec", "hevcenc", "jpegdec", "jpegenc", "mpeg2dec", "mpeg4dec",
  "vc1dec", "vp8dec", "vp8enc", "vp9dec", "vp9enc",
]
let bootImage = "h264dec"

func firmwarePath(_ name: String) -> String { "/lib/firmware/cix/vpu/" + name + ".fwb" }

/// A file of the device's firmware, as devmgr gave it, or no bytes.
func readFirmware(_ ns: Namespace?, _ path: String) -> [UInt8] {
  guard let ns, let m = try? ns.memory(path, executable: false), m.size >= 4,
    let mapping = try? VMO.map(m.vmo, length: Int(m.size), writable: false)
  else { return [] }
  return mapping.read(at: 0, count: Int(m.size))
}

@main struct VPUDriver {
  static func main() {
    let startup = Startup.current
    var resources = DeviceResources(take: { startup.take($0)?.release() })
    let noncoherent = startup.args.contains { $0.utf8.elementsEqual("--noncoherent".utf8) }
    var status: [String] = []
    var headline = ""
    var step = "probe"
    var lsidCount = 0, usableCores = 0
    var booted = false
    var images: [String] = []
    var host: VPUHost?

    do throws(StepFailed) {
      guard let rcsuRegs = try? resources.map(bar: 0) else { throw StepFailed(step: step, text: "no RCSU window") }
      guard let engineRegs = try? resources.map(bar: 1) else { throw StepFailed(step: step, text: "no engine window") }
      let rcsu = Window(rcsuRegs)
      let engine = Window(engineRegs)
      let probe: VPUProbe
      do throws(VPUPowerError) {
        probe = try VPUPowerUp.run(rcsu: rcsu, engine: engine, clock: DeviceClock(), lines: &status)
      } catch {
        throw StepFailed(step: step, text: error.description)
      }
      headline = "\(probe.id.family ?? "?") \(hex(probe.id.raw)), \(probe.usableCores) of \(probe.coreCount) cores, "
        + "\(probe.lsidCount) LSIDs"
      lsidCount = probe.lsidCount
      usableCores = probe.usableCores
      status.append("probed")

      // The firmware images' headers: what the board ships, and the protocol it speaks.
      step = "firmware"
      let files = try? Namespace(startup)
      var booting: (file: [UInt8], image: VPUFirmwareImage)?
      for name in imageNames {
        let file = readFirmware(files, firmwarePath(name))
        if file.isEmpty {
          status.append("firmware \(name).fwb: not there")
          continue
        }
        do throws(VPUFirmwareError) {
          let image = try VPUFirmwareImage.parse(file)
          status.append("firmware \(name).fwb: " + image.summary)
          images.append(name)
          if name.utf8.elementsEqual(bootImage.utf8) { booting = (file, image) }
        } catch {
          status.append("firmware \(name).fwb refused: \(error)")
        }
      }
      guard let (file, image) = booting else {
        throw StepFailed(step: step, text: "no \(bootImage).fwb to boot")
      }
      guard let bti = resources.takeBTI() else { throw StepFailed(step: step, text: "no BTI") }
      let memory = PinnedMemory(bti: bti, coherent: !noncoherent)
      guard let made = try? VPUHost(memory: memory, engine: engine, probe: probe, files: files) else {
        throw StepFailed(step: step, text: "no doorbell counter")
      }

      // The handshake. A first attempt as the spec lays the address space out; if no core starts, a second with a zero
      // page at each instance's base, which the spec doesn't say but a core reading the start of instance 0 might need.
      step = "boot"
      var outcome = bootFirmware(memory: memory, engine: engine, probe: probe, file: file, image: image, firstPage: false, lines: &status)
      if outcome.core == nil && !outcome.booted {
        status.append("no core started: trying again with a zero page at each instance's base")
        outcome = bootFirmware(memory: memory, engine: engine, probe: probe, file: file, image: image, firstPage: true, lines: &status)
      }
      guard outcome.booted else {
        throw StepFailed(step: step, text: outcome.core == nil ? "the firmware didn't start on a core" : "the firmware started but didn't answer")
      }
      status.append("firmware booted: \(bootImage) \(image.version), protocol \(image.protocolMajor).\(image.protocolMinor), on core \(outcome.core ?? -1)")
      status.append("budget name=video.vpu.boot_ms value=\(outcome.milliseconds) unit=ms limit=2000")
      booted = true
      host = made
      headline += ", firmware \(image.version) protocol \(image.protocolMajor).\(image.protocolMinor) booted in \(outcome.milliseconds) ms"
    } catch {
      status.append("FAILED at \(error.step): \(error.text)")
    }
    var text = ""
    for l in status { text += l + "\n" }
    print("vpu: " + (headline.isEmpty ? status.joined(separator: "; ") : headline))
    if let last = status.last, last.utf8.starts(with: "budget ".utf8) { print(last) }

    do throws(Status) {
      let dispatcher = try IPCDispatcher()
      let tree = NodeTree(dispatcher: dispatcher)
      // The video class's files for the engine (D207): its caps and status, `clone` and the
      // sessions. A session is made and set up as the engine's codecs allow, and refused at
      // `start` until the host runs a codec on the engine.
      let shown = text
      let up = booted
      let running = host
      let spec = VideoCatalog.engine(
        images: images, lsids: lsidCount, cores: usableCores, ready: { up },
        makeEngine: { image, ready in
          if let running { return HardwareEngine(host: running, image: image) }
          return FirmwareEngine(image: image, ready: ready)
        })
      let device = VideoDevice(tree: tree, spec: spec, status: { shown })
      device.install()
      if let running { startPoller(device, running.wake) }
      guard let export = startup.export() else { Process.exit(code: 2) }
      try tree.serve(export)
      try dispatcher.run()
    } catch {
      Process.exit(code: 1)
    }
    _ = consume resources
  }
}

/// The thread that works the sessions whose engine runs by itself: every millisecond while one has work in flight,
/// and asleep on the doorbell the sessions ring when none has.
func startPoller(_ device: VideoDevice, _ wake: EngineWake) {
  _ = try? Thread.spawn {
    while true {
      wake.wait()
      var idle = 0
      while idle < 3 {
        if device.pollEngines() { idle = 0 } else { idle += 1 }
        sleep(until: Clock.monotonic() + 1_000_000)
      }
    }
  }.release()
}
