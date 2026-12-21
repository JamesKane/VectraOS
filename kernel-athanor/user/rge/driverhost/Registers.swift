// [BM] The one name Croi's rge(3) chip code (drivers/net/rge/lib/Chip.swift) takes from its driver host: a device's registers, as Athanor maps
// them (a BAR through a window of the root lease, Device memory), each access made once, in order, at its width.
import Sys

public struct Registers: ~Copyable {
    public let base: UInt64
    public init(base: UInt64) { self.base = base }

    public func load64(_ o: Int) -> UInt64 { mmioRead(base + UInt64(o), width: 8) }
    public func load32(_ o: Int) -> UInt32 { UInt32(truncatingIfNeeded: mmioRead(base + UInt64(o), width: 4)) }
    public func load16(_ o: Int) -> UInt16 { UInt16(truncatingIfNeeded: mmioRead(base + UInt64(o), width: 2)) }
    public func load8(_ o: Int) -> UInt8 { UInt8(truncatingIfNeeded: mmioRead(base + UInt64(o), width: 1)) }
    public func store64(_ o: Int, _ v: UInt64) { mmioWrite(base + UInt64(o), width: 8, v) }
    public func store32(_ o: Int, _ v: UInt32) { mmioWrite(base + UInt64(o), width: 4, UInt64(v)) }
    public func store16(_ o: Int, _ v: UInt16) { mmioWrite(base + UInt64(o), width: 2, UInt64(v)) }
    public func store8(_ o: Int, _ v: UInt8) { mmioWrite(base + UInt64(o), width: 1, UInt64(v)) }
}
