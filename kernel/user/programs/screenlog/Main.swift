// [BM] screenlog: the kernel's log on the boot framebuffer while userboot runs the probes, so that a board under test shows what it does. userboot
// hands it the framebuffer and the log, and ends it before the launcher starts, whose console (console(4)) then draws the same log from its oldest
// record. A boot without a framebuffer has none. It says nothing itself.
import Console
import Ring
import Sys

/// The log's mapping, for as long as the program runs: a local's would end at its last use, before the loop.
final class LogMapping {
    let mapping: Mapping
    init(_ mapping: consuming Mapping) { self.mapping = mapping }
}
nonisolated(unsafe) var kept: LogMapping? = nil

func run(_ started: Startup) throws(Status) {
    guard let granted = Framebuffer.granted(started), let log = started.take(HandleType.log) else { return }
    let fb = granted.framebuffer, at = try Framebuffer.map(fb, granted.window)
    let size = RingLayout.size(slotSize: LogRing.slotSize, count: LogRing.slotCount)!
    let mapped = LogMapping(try Mapping(log, length: UInt64(size), writable: false))
    kept = mapped
    guard var ring = unsafe NativeRing(attaching: mapped.mapping.address, size: size, producer: false, slotSize: LogRing.slotSize, format: LogRing.format,
                                       flags: RingLayout.overwrite) else { throw .invalid }
    let renderer = unsafe Renderer(unsafe: UnsafeMutableRawPointer(bitPattern: UInt(at))!, width: Int(fb.width), height: Int(fb.height), stride: Int(fb.stride),
                                   format: fb.bgr ? .rgbx888 : .bgr888x, font: fb.width >= 2560 ? Font.spleen16x32 : Font.spleen8x16)
    var grid = renderer.grid(), text = LogText(), slot = [UInt8](repeating: 0, count: LogRing.slotSize)
    // Nothing wakes a reader of the log: it looks ten times a second.
    while true {
        var dropped: UInt64 = 0, read = false
        while unsafe slot.withUnsafeMutableBytes({ unsafe ring.read(to: $0.baseAddress!, dropped: &dropped) }) {
            let record = LogRing.record(slot)
            grid.write(text.shown(time: record.time, record.text))
            read = true
        }
        if read { renderer.render(&grid) }
        sleep(until: Clock.monotonic() + 100_000_000)
    }
}

@_cdecl("user_main")
public func userMain(_ startup: UInt64, _ unused: UInt64) {
    do { let started = try Startup.run(at: startup); try run(started) } catch { Process.exit(code: 0xe000 | UInt64(error.rawValue)) }
    Process.exit(code: 0)
}
