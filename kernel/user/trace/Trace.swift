// [BM] Trace, as far as the IPC runtime, the generated code and the SDK need it: names and a switch that is off. The trace writer follows
// with the log ring; until then nothing is recorded.

public struct TraceName {
    public init(_ name: StaticString) {}
}

public enum TraceCategory { case ipc, app, frame }

public enum Trace {
    public static func enabled(_ category: TraceCategory) -> Bool { false }
    public static func now() -> UInt64 { 0 }
    public static func flow(_ id: UInt64, _ name: TraceName, _ category: TraceCategory, at time: UInt64 = 0) {}
    public static func zone(_ name: TraceName, _ category: TraceCategory, since start: UInt64) {}
    public static func counter(_ name: TraceName, _ value: Int64, _ category: TraceCategory) {}
}

public func flowID(channel: UInt64, txid: UInt32) -> UInt64 { channel << 32 | UInt64(txid) }
