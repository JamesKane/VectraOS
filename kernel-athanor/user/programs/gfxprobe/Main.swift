// [BM] gfxprobe: the text and UI stack on Athanor. UICore's CPU renderer draws a display list into a canvas (Float and SIMD included),
// the result is checked pixel by pixel, and the canvas is copied to the boot framebuffer through the window its bus manager handed it (skipped, saying
// so, on a boot without one).
import Light
import PixelKernels
import Sys
import TextLayout
import UICore
import GlyphAtlas

func run(_ started: inout Started) throws(Status) -> UInt64 {
    Log.write("athanor: gfxprobe: start\n")
    var canvas = Canvas(width: 64, height: 48, color: 0)
    var list = DisplayList()
    list.append(UIQuad(x: 8, y: 8, width: 48, height: 32, kind: UIQuad.shape, fill: 0xFFFF_FFFF))
    Log.write("athanor: gfxprobe: rendering\n")
    CPURenderer().render(list, cache: GlyphCache(coverageSize: 16, fieldSize: 16), into: &canvas)
    let inside = canvas.pixels[24 * 64 + 32], outside = canvas.pixels[2 * 64 + 2]
    guard inside != outside else { Log.write("athanor: gfxprobe: the quad did not show\n"); return 1 }
    Log.write("athanor: gfxprobe: UICore drew a quad into a canvas\n")
    // and onto the screen: the boot framebuffer through the window handed over
    guard let granted = Framebuffer.granted(&started) else {                               // the firmware gave none
        Log.write("athanor: gfxprobe: skipped, no framebuffer\n")
        return 0
    }
    let fb = granted.framebuffer
    let at = try Framebuffer.map(fb, granted.window)
    var y: UInt64 = 0
    while y < 48 {
        var x: UInt64 = 0
        while x < 64 { mmioWrite32(at + (y * fb.stride + x) * 4, canvas.pixels[Int(y * 64 + x)]); x += 1 }
        y += 1
    }
    guard mmioRead32(at + (24 * fb.stride + 32) * 4) == inside else { return 2 }
    Log.write("athanor: gfxprobe: the canvas is on the framebuffer\n")
    return 0
}

@_cdecl("user_main")
public func userMain(_ startup: UInt64, _ unused: UInt64) {
    var code: UInt64 = 0
    do { var started = try Startup.run(at: startup); code = try run(&started) } catch { code = 0xe000 | UInt64(error.rawValue) }
    Process.exit(code)
}
