// [BM] Trace, as far as the IPC runtime and the generated code need it: names and a switch that is off. The trace writer follows with the
// log ring; until then no flow is recorded.

public struct TraceName {
    public init(_ name: StaticString) {}
}

public enum TraceCategory { case ipc }

public enum Trace {
    public static func enabled(_ category: TraceCategory) -> Bool { false }
    public static func now() -> UInt64 { 0 }
    public static func flow(_ id: UInt64, _ name: TraceName, _ category: TraceCategory, at time: UInt64 = 0) {}
}

public func flowID(channel: UInt64, txid: UInt32) -> UInt64 { channel << 32 | UInt64(txid) }
