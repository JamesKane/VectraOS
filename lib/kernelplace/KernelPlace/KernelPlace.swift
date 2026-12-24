// SPDX-License-Identifier: BSD-3-Clause

/// Where the UEFI loader puts the kernel's layout (kernel/kernel/include/handoff.h): the lowest place in free RAM at or above 4 GiB, and with none
/// there the highest below. The layout is 8 MiB, on a 2 MiB boundary and inside one GiB, since the kernel maps it with 2 MiB blocks from one table.
///
/// The caller offers every range the firmware's map has free, in any order, and then reads `base`.
public struct KernelPlace {
    /// The layout's size (LAYOUT_BYTES).
    public static var bytes: UInt64 { 8 << 20 }
    private static var step: UInt64 { 2 << 20 }
    private static var gib: UInt64 { 1 << 30 }
    /// Programs' addresses start here on both architectures, and the kernel is mapped one to one below them.
    private static var ceiling: UInt64 { 128 * gib }
    private static var high: UInt64 { 4 * gib }

    /// What an architecture leaves of the RAM below 4 GiB.
    public struct Low {
        public let from: UInt64, to: UInt64
        /// The boot table maps GiB 0 as devices.
        public static var arm64: Low { Low(from: 1 << 30, to: 4 << 30) }
        /// The other cores start in low memory, and the boot table maps GiB 2 and 3 uncached.
        public static var amd64: Low { Low(from: 16 << 20, to: 2 << 30) }
    }

    private let low: Low
    private var above: UInt64?
    private var below: UInt64?

    public init(low: Low) { self.low = low }

    /// The place, once every free range was offered; nil if none holds the layout.
    public var base: UInt64? { above ?? below }

    /// A free range of RAM, `size` bytes at `start`.
    public mutating func offer(_ start: UInt64, _ size: UInt64) {
        let (sum, wraps) = start.addingReportingOverflow(size)
        let end = wraps ? UInt64.max : sum
        if let place = Self.lowest(max(start, Self.high), min(end, Self.ceiling)), place < above ?? .max { above = place }
        if let place = Self.highest(max(start, low.from), min(end, low.to)), below.map({ place > $0 }) ?? true { below = place }
    }

    private static func lowest(_ from: UInt64, _ to: UInt64) -> UInt64? {
        guard from < to else { return nil }
        var at = (from + step - 1) & ~(step - 1)
        if at / gib != (at + bytes - 1) / gib { at = (at / gib + 1) * gib }
        return at + bytes <= to ? at : nil
    }

    private static func highest(_ from: UInt64, _ to: UInt64) -> UInt64? {
        guard from < to, to - from >= bytes else { return nil }
        var at = (to - bytes) & ~(step - 1)
        if at / gib != (at + bytes - 1) / gib { at = (at / gib + 1) * gib - bytes }
        return at >= from ? at : nil
    }
}
