// SPDX-License-Identifier: BSD-3-Clause

// VectraOS's rule table (docs/performance.md): which rule each measurement
// is judged by. The mechanism is Judge.swift (todhchai's); the names here
// are this tree's. A budget's limit comes from whoever reports it (the
// kernel's and m2's `budget ... limit=` lines), so the rules here only set
// how much noise a measurement may show before it counts as a regression.

extension Rule {
  /// The kernel's and m2's boot budgets (croi's tools/bench.py RULES,
  /// sized from what the same tree measured under KVM on a shared
  /// machine, 2026-10-10: channel_call 1.39-1.42 µs quiet, 1.8-2.2 µs with
  /// a build running). Floors in seconds, or in the count or bytes.
  static let boot: [String: (tolerance: Double, floor: Double)] = [
    "syscall.null": (0.25, 10e-9),
    "ipc.channel_call": (0.15, 150e-9),
    "port.wake_median": (0.25, 300e-9),
    "port.wake_p99": (0.50, 5e-6),
    "counter.wake_median": (0.25, 300e-9),
    "counter.wake_p99": (0.50, 5e-6),
    "timer.wake_error_p99": (0.50, 20e-6),
    "process.spawn_to_main": (0.50, 30e-6),
    "trace.probe_enabled": (0.25, 5e-9),
    "irq.wait_wake_median": (0.25, 3e-6),
    "boot.userboot_start": (0.15, 15e-3),
    "boot.userboot_start_selftests": (0.25, 300e-3),
    "edf.deadline_misses": (0.0, 0.5),
    "edf.worst_wake": (0.50, 20e-6),
    "power.shutdown_kernel": (0.50, 1e-3),
    "power.log_drain": (0.50, 20e-3),
    "idle.wakeups": (0.0, 0.5),
    // D209: debuglog records the console never printed, at the launcher's end.
    "log.dropped": (0.0, 0.5),
    // D169: a supply's end to SUPPLY_ENDED with a holder that lets go at once
    // (a polled wait: 20 us steps, so tens of us; no limit until measured on hardware).
    "supply.end_to_clear": (0.50, 50e-6),
    "ring.per_1000_slots": (0.25, 2e-6),
    "ring.round_trip": (0.25, 50e-9),
    // Under KVM, the host's stalls of a side past its 50 µs spin: 0-11 in
    // a boot, the same at 01b3437 (2026-10-18). On hardware m2 limits it to 0.
    "ring.kicks": (0.50, 8),
    // The services' resident memory (V2's exit, < 32 MiB), from the
    // services boot: bootfs and heaps, steady to a few pages.
    "services.rss": (0.10, 1_048_576),
    // 64 MiB between two memory files through NodeFile (D103), from the
    // services boot: its rings, the copies and the threads' handoffs.
    "node.file_copy": (0.25, 10e-3),
    // V4's file budgets, from the services boot's /data (D105): a mapped
    // 4 KiB read, a live query's update, fsync's and a group commit's
    // p99s, four readers against one (x100), a warm 100k listing; a page
    // read again after its eviction, and 64 MiB read cold (D131).
    "fs.read_4k": (0.25, 200e-9),
    "fs.live_update": (0.50, 50e-6),
    "fs.fsync_p99": (0.50, 1e-3),
    "fs.commit_64_p99": (0.50, 2e-3),
    "fs.readers_4_x100": (0.25, 20),
    "fs.list_100k": (0.50, 2e-3),
    "fs.refault_4k": (0.50, 10e-6),
    "fs.seq_read_64m": (0.25, 20e-3),
    // An encrypted volume's cipher, a 4 KiB block (D153), from the same boot.
    "crypto.aes_xts_4k": (0.25, 200e-9),
    "tracker.list_100k": (0.50, 10e-3),
    // The cpu link, from the cpu boot (boot-cpu's terminal): the first
    // call after the boot, 10-56 ms; a 64 MiB copy from /mnt/term, 0.52 s;
    // a warm boot's return, 0.42 s (2026-10-18). Host processes and
    // QEMU's network between, so wider floors.
    "remote.first_call": (0.50, 50e-3),
    "remote.copy": (0.25, 100e-3),
    "remote.warmboot": (0.25, 150e-3),
  ]

  /// The rule for a measurement, by name.
  public static func `for`(_ name: String) -> Rule {
    switch name {
    case "trace.zone.enabled": return .traceZoneEnabled
    case "trace.zone.disabled": return .traceZoneDisabled
    default: break
    }
    if let r = boot[name] { return Rule(tolerance: r.tolerance, floor: r.floor, window: 5) }
    if name.hasPrefix("build.clean.") { return .cleanBuild }
    if name.hasPrefix("build.") { return .buildTime }
    // A boot budget not in the table yet: croi's default, +25% and no floor.
    return Rule(tolerance: 0.25, floor: 0, window: 5)
  }
}
