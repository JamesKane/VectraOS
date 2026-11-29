// SPDX-License-Identifier: BSD-3-Clause

// kit-gpu-test (boot-venus; D193): a Kit window drawn on the GPU, in full Swift over tier 1's builds of Kit, UIGPU
// and Loinnir, beside Radharc.
// - The window's frames are the GPU's (`drawsOnGPU`, `gpuFrames`), and its background is on the screen as the theme's:
//   the pixels went from the GPU's image to Radharc's frame, and a pixel of the window is the CPU renderer's colour.
// - The theme loaded through theme/ctl: the window redrawn in Neon Tab, on the GPU, its pixel the new theme's.
// - A frame the GPU won't draw (past `KitGPU.maxQuads`) is drawn on the CPU: the window's background is Platinum
//   Indigo's again, on the screen, and `gpuRefused` says the GPU was refused.
// The faces are those of /lib/fonts; the program exits with the failures it counted.

import Kit
import KitGPU
import KitPlatform
import Node
import Sys
import VX
import VectraOSLibc

/// The screen's pixel at x, y (Radharc's `pixel`), as six hex digits.
func pixel(_ ns: Namespace, _ x: Int, _ y: Int) -> String {
  guard var p = try? ns.open("/svc/windows/pixel"), (try? p.writeText("\(x) \(y)")) != nil,
    let text = try? p.readText()
  else { return "" }
  return String(text.filter { $0 != "\n" })
}

func hex(_ c: UInt32) -> String {
  let s = String(c & 0xFF_FFFF, radix: 16)
  return String(repeating: "0", count: 6 - s.count) + s
}

/// Until the screen's pixel at x, y is within `slack` steps of `want` (six hex digits) in each channel, or 20 s (other windows of the boot, vulkan-present's, come and go over the screen). The
/// GPU's blend of a window's opaque background is the colour to a step, sRGB's rounding.
func shows(_ ns: Namespace, _ x: Int, _ y: Int, _ want: String, slack: Int = 1) -> Bool {
  func near(_ a: String, _ b: String) -> Bool {
    guard a.count == 6, b.count == 6 else { return false }
    let x = Array(a.utf8), y = Array(b.utf8)
    func digit(_ c: UInt8) -> Int { Int(c >= 0x61 ? c - 0x61 + 10 : c - 0x30) }
    for i in stride(from: 0, to: 6, by: 2) {
      let u = digit(x[i]) * 16 + digit(x[i + 1]), v = digit(y[i]) * 16 + digit(y[i + 1])
      if abs(u - v) > slack { return false }
    }
    return true
  }
  for _ in 0..<1000 {
    if near(pixel(ns, x, y), want) { return true }
    sleep(until: .now + .milliseconds(20))
  }
  print("kit-gpu-test: pixel \(x),\(y) is \(pixel(ns, x, y)), not \(want)")
  return false
}

@MainActor final class Form: App {
  var counted = 0
  var title: String { "Form" }
  var actions: [ActionHandler] { [] }
  var body: Group {
    VStack {
      Text("Drawn on the GPU")
      HStack {
        Button("Count") { [self] in counted += 1 }
        Button("Cancel") {}
      }
    }
  }
}

enum Step { case shown, neon, refused, done }

@main struct KitGPUTest {
  @MainActor static func main() async {
    guard let ns = processNamespace() else {
      print("kit-gpu-test: FAILED: no namespace")
      exit(1)
    }
    let session: Session
    do { session = try Session() } catch {
      print("kit-gpu-test: FAILED: a session: \(error)")
      exit(1)
    }
    session.drawOnGPU()
    let window: KitWindow
    do { window = try session.open(Form(), width: 320, height: 160, at: (600, 300)) } catch {
      print("kit-gpu-test: FAILED: a window: \(error)")
      exit(1)
    }
    check(window.drawsOnGPU, "the window has a GPU to draw on")
    // A point of the window's background, on the screen.
    let (bx, by) = (600 + 316, 300 + 156)
    var step = Step.shown
    var framesBefore = 0
    session.afterFrame = { w in
      switch step {
      case .shown where window.gpuFrames > 0:
        check(shows(ns, bx, by, hex(session.theme.color("chrome"))),
              "the window's background is on the screen in the theme (\(window.gpuFrames) frames on the GPU)")
        check(window.gpuRefused == 0, "the GPU refused no frame")
        framesBefore = window.gpuFrames
        guard var ctl = try? ns.open("/svc/windows/theme/ctl"), (try? ctl.writeText("load neon-tab\n")) != nil else {
          check(false, "Neon Tab is loaded")
          return true
        }
        step = .neon
      case .neon where session.theme.name == "neon-tab" && window.gpuFrames > framesBefore:
        check(true, "the session follows the theme to Neon Tab, and its window is drawn again on the GPU")
        check(shows(ns, bx, by, hex(session.theme.color("chrome"))), "the window is redrawn in Neon Tab on the screen")
        // Frames of more quads than the renderer's bound are drawn on the CPU.
        KitGPU.maxQuads = 2
        guard var ctl = try? ns.open("/svc/windows/theme/ctl"), (try? ctl.writeText("load platinum-indigo\n")) != nil
        else {
          check(false, "Platinum Indigo is loaded again")
          return true
        }
        step = .refused
      case .refused where session.theme.name == "platinum-indigo" && window.gpuRefused > 0:
        check(true, "a frame the GPU is given and won't draw is drawn on the CPU (\(window.gpuRefused) refused)")
        check(shows(ns, bx, by, hex(session.theme.color("chrome"))), "the window is drawn in Platinum Indigo by the CPU")
        KitGPU.maxQuads = 1 << 18
        step = .done
        return true
      default: break
      }
      return false
    }
    await session.run()
    check(step == .done, "every step is taken")
    print(failures == 0 ? "kit-gpu-test: passed" : "kit-gpu-test: \(failures) failed")
    exit(failures == 0 ? 0 : 1)
  }
}
