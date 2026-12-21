// [BM] fbprobe: maps the boot framebuffer through a window of the root lease, draws a pattern, and reads it back. A boot without a
// framebuffer skips it, saying so.
import Sys

func run() throws(Status) -> UInt64 {
    let lease = try Lease.root()
    let fb: Framebuffer
    do throws(Status) { fb = try Lease.framebuffer(lease) } catch {
        guard error == .invalid else { throw error }                                       // PLATFORM's answer when the firmware gave none
        Log.write("athanor: fbprobe: skipped, no framebuffer\n")
        return 0
    }
    Log.write("athanor: fbprobe: " + String(fb.width) + "x" + String(fb.height) + ", stride " + String(fb.stride) + ", " + (fb.bgr ? "BGRX" : "RGBX") + "\n")
    guard fb.width >= 640, fb.height >= 480, fb.stride >= fb.width else { return 1 }
    let base = fb.base & ~4095
    let length = (fb.base + fb.stride * fb.height * 4 + 4095) & ~4095 - base
    let window = try Lease.window(lease, base: base, length: length)
    let at = try Windows.map(window, length: length) + (fb.base - base)
    // four coloured bands, one word per pixel, then read the corners and the middle back
    let colours: [UInt32] = [0x00ff0000, 0x0000ff00, 0x000000ff, 0x00ffffff]
    var y: UInt64 = 0
    while y < fb.height {
        let c = colours[Int(y * 4 / fb.height)]
        var x: UInt64 = 0
        while x < fb.width { mmioWrite32(at + (y * fb.stride + x) * 4, c); x += 1 }
        y += 1
    }
    guard mmioRead32(at) == colours[0], mmioRead32(at + ((fb.height - 1) * fb.stride + fb.width - 1) * 4) == colours[3],
          mmioRead32(at + ((fb.height / 2 + 1) * fb.stride + fb.width / 2) * 4) == colours[2] else { return 2 }
    Log.write("athanor: fbprobe: the framebuffer took and kept four bands\n")
    return 0
}

@_cdecl("user_main")
public func userMain(_ startup: UInt64, _ unused: UInt64) {
    var code: UInt64 = 0
    do { _ = try Startup.run(at: startup); code = try run() } catch { code = 0xe000 | UInt64(error.rawValue) }
    Process.exit(code)
}
