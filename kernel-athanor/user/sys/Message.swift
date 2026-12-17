// [BM] An IPC message: up to 32 words (256 bytes), the last `handleCount` (0 to 3) of them handles that travel with it (abi.h).

public struct Message {
    public static let capacity = 32
    var storage: (UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64,
                  UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64)
    /// Words in use, the handles among them.
    public var count: Int = 0
    /// How many of the last words are handles.
    public var handleCount: Int = 0

    public init() {
        storage = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
    }

    public subscript(_ i: Int) -> UInt64 {
        get { withUnsafePointer(to: storage) { p in p.withMemoryRebound(to: UInt64.self, capacity: 32) { unsafe $0[i] } } }
        set { withUnsafeMutablePointer(to: &storage) { p in p.withMemoryRebound(to: UInt64.self, capacity: 32) { unsafe $0[i] = newValue } } }
    }

    /// The `words` argument of a call: the count in the low byte, the handles' count in bits 8 and 9.
    var wordsArgument: UInt64 { UInt64(count) | UInt64(handleCount) << 8 }
    mutating func address() -> UInt64 { withUnsafeMutablePointer(to: &storage) { UInt64(UInt(bitPattern: $0)) } }
    mutating func take(words value: UInt64) { count = Int(value & 0xffff_ffff); handleCount = Int((value >> 32) & 3) }
}
