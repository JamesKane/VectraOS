// A growable array built from single pages, for what a program grows in
// the kernel. Swift, with no imports: the kernel compiles this file into
// its own module (kernel/CMakeLists.txt) with the heap and the PMM as its
// memory (Vm/ChunkMemory.swift), and the host's ChunkedArray target
// compiles the same file for ChunkedArrayTests, whose memory can fail on
// demand.
//
// A UniqueArray grows by copying into one contiguous allocation twice the
// size, so a list a program makes long (its mappings, a VMO's pages) needs
// ever larger runs of free pages, which a fragmented machine doesn't have,
// and the runtime traps when it can't get one. This array never asks for
// more than a page: elements live in leaves of one page (a small array's
// one leaf is a smaller block that doubles up to a page), reached through
// directory pages of 512 leaf or directory addresses, as deep as the count
// needs, like the VMO's PageList. Every growth can fail, and says so;
// nothing is changed by a growth that fails.
//
// Indexing is a shift and a mask per level: a leaf holds a power of two of
// elements. Elements are BitwiseCopyable and moved by copying.

/// Where an array's blocks come from: `bytes` is a power of two of at most
/// `ChunkedArrays.pageSize`, aligned to itself (up to 16) or to a page.
public protocol ChunkMemory {
    static func allocate(bytes: Int) -> UnsafeMutableRawPointer?
    static func free(_ block: UnsafeMutableRawPointer, bytes: Int)
}

public enum ChunkedArrays {
    public static var pageSize: Int { 4096 }
    /// A directory page's entries.
    public static var fanout: Int { 512 }
    static var fanoutShift: Int { 9 }
    /// The smallest block a small array starts with.
    static var smallestBlock: Int { 256 }
}

@safe public struct ChunkedArray<Element: BitwiseCopyable, Memory: ChunkMemory>: ~Copyable {
    /// With `levels` 0 the one leaf (`leafBytes` long), else the top directory.
    private var root: UnsafeMutableRawPointer? = nil
    /// Directory levels above the leaves.
    private var levels = 0
    /// The one leaf's size while `levels` is 0; a page after.
    private var leafBytes = 0
    public private(set) var count = 0

    public init() {}

    deinit {
        if let root = unsafe root { unsafe Self.freeTree(root, levels, leafBytes) }
    }

    /// Elements a page leaf holds: a power of two (at least 1).
    static var perLeaf: Int {
        let fit = ChunkedArrays.pageSize / max(MemoryLayout<Element>.stride, 1)
        return fit == 0 ? 1 : 1 << (Int.bitWidth - 1 - fit.leadingZeroBitCount)
    }
    static var leafShift: Int { perLeaf.trailingZeroBitCount }
    static var leafBlockBytes: Int { perLeaf * max(MemoryLayout<Element>.stride, 1) }

    /// How many elements fit with what is allocated now.
    public var capacity: Int {
        if unsafe root == nil { return 0 }
        if levels == 0 { return leafBytes / max(MemoryLayout<Element>.stride, 1) }
        return Self.perLeaf << (ChunkedArrays.fanoutShift * levels)
    }

    public var isEmpty: Bool { count == 0 }

    public subscript(_ index: Int) -> Element {
        get {
            precondition(index >= 0 && index < count, "ChunkedArray index out of range")
            return unsafe slot(index).load(as: Element.self)
        }
        set {
            precondition(index >= 0 && index < count, "ChunkedArray index out of range")
            unsafe slot(index).storeBytes(of: newValue, as: Element.self)
        }
    }

    public var last: Element? { count == 0 ? nil : self[count - 1] }

    /// Makes room for `wanted` elements (every leaf below it allocated), so
    /// that appends and inserts up to it can't fail. False, with nothing
    /// changed that holds an element, if memory ran out.
    public mutating func reserve(_ wanted: Int) -> Bool {
        guard wanted > count else { return true }
        // The small leaf, doubling up to a page.
        if levels == 0, wanted * max(MemoryLayout<Element>.stride, 1) <= Self.leafBlockBytes {
            let stride = max(MemoryLayout<Element>.stride, 1)
            var bytes = max(leafBytes, ChunkedArrays.smallestBlock)
            while bytes < wanted * stride { bytes <<= 1 }
            bytes = min(bytes, Self.leafBlockBytes)
            guard unsafe root == nil || bytes > leafBytes else { return true }
            let size = Self.blockSize(bytes)
            guard let block = unsafe Memory.allocate(bytes: size) else { return false }
            if let old = unsafe root {
                unsafe block.copyMemory(from: old, byteCount: count * stride)
                unsafe Memory.free(old, bytes: Self.blockSize(leafBytes))
            }
            unsafe root = block
            leafBytes = bytes
            return true
        }
        // A page leaf, under directories.
        if levels == 0, leafBytes < Self.leafBlockBytes, let old = unsafe root {
            guard let block = unsafe Memory.allocate(bytes: Self.blockSize(Self.leafBlockBytes)) else { return false }
            unsafe block.copyMemory(from: old, byteCount: count * max(MemoryLayout<Element>.stride, 1))
            unsafe Memory.free(old, bytes: Self.blockSize(leafBytes))
            unsafe root = block
            leafBytes = Self.leafBlockBytes
        }
        if unsafe root == nil {
            guard let block = unsafe Memory.allocate(bytes: Self.blockSize(Self.leafBlockBytes)) else { return false }
            unsafe root = block
            leafBytes = Self.leafBlockBytes
        }
        // Deep enough: a new top directory over the old root keeps every
        // index where it was.
        while Self.perLeaf << (ChunkedArrays.fanoutShift * levels) < wanted {
            guard let top = unsafe Self.directory() else { return false }
            unsafe top.storeBytes(of: UInt(bitPattern: root), as: UInt.self)
            unsafe root = top
            levels += 1
        }
        // Every leaf below `wanted`.
        let lastLeaf = (wanted - 1) >> Self.leafShift
        var leaf = count == 0 ? 0 : (count - 1) >> Self.leafShift
        while leaf <= lastLeaf {
            guard makeLeaf(leaf) else { return false }
            leaf += 1
        }
        return true
    }

    /// Appends `element`; false if memory ran out (the array unchanged).
    public mutating func append(_ element: Element) -> Bool {
        guard reserve(count + 1) else { return false }
        count += 1
        self[count - 1] = element
        return true
    }

    /// Inserts `element` at `index`, moving the rest up; false if memory ran
    /// out (the array unchanged).
    public mutating func insert(_ element: Element, at index: Int) -> Bool {
        precondition(index >= 0 && index <= count, "ChunkedArray insert out of range")
        guard reserve(count + 1) else { return false }
        count += 1
        var i = count - 1
        while i > index {
            self[i] = self[i - 1]
            i -= 1
        }
        self[index] = element
        return true
    }

    /// Removes and returns the element at `index`, moving the rest down.
    /// Memory stays until `removeAll` or the array's end.
    @discardableResult
    public mutating func remove(at index: Int) -> Element {
        let element = self[index]
        var i = index
        while i + 1 < count {
            self[i] = self[i + 1]
            i += 1
        }
        count -= 1
        return element
    }

    public mutating func popLast() -> Element? {
        guard count > 0 else { return nil }
        let element = self[count - 1]
        count -= 1
        return element
    }

    /// Empties the array and keeps its memory: appends up to what it held
    /// can't fail.
    public mutating func removeAll(keepingCapacity: Bool) {
        guard keepingCapacity else { return removeAll() }
        count = 0
    }

    /// Empties the array and gives its memory back.
    public mutating func removeAll() {
        if let root = unsafe root { unsafe Self.freeTree(root, levels, leafBytes) }
        unsafe root = nil
        levels = 0
        leafBytes = 0
        count = 0
    }

    /// `count` copies of `value`, or nil if memory ran out.
    public static func make(repeating value: Element, count: Int) -> Self? {
        var array = Self()
        guard array.reserve(count) else { return nil }
        for _ in 0..<count {
            array.count += 1
            array[array.count - 1] = value
        }
        return array
    }

    // MARK: The tree

    /// What a block of `bytes` is asked for as: a small leaf's own size
    /// (at least the smallest block), else a page.
    private static func blockSize(_ bytes: Int) -> Int {
        bytes > ChunkedArrays.pageSize / 2 ? ChunkedArrays.pageSize : max(bytes, ChunkedArrays.smallestBlock)
    }

    /// A zeroed directory page.
    private static func directory() -> UnsafeMutableRawPointer? {
        guard let page = unsafe Memory.allocate(bytes: ChunkedArrays.pageSize) else { return nil }
        unsafe page.initializeMemory(as: UInt8.self, repeating: 0, count: ChunkedArrays.pageSize)
        return unsafe page
    }

    /// The directory entry for `leaf` at `level` (0 the top) of a tree of
    /// `levels`.
    @inline(__always)
    private static func entry(_ node: UnsafeMutableRawPointer, _ leaf: Int, _ level: Int, _ levels: Int)
        -> UnsafeMutableRawPointer
    {
        let shift = ChunkedArrays.fanoutShift * (levels - 1 - level)
        let at = (leaf >> shift) & (ChunkedArrays.fanout - 1)
        return unsafe node + at * MemoryLayout<UInt>.stride
    }

    /// Allocates the leaf `leaf` (and its directories) if missing.
    private mutating func makeLeaf(_ leaf: Int) -> Bool {
        guard levels > 0 else { return leaf == 0 }
        var node = unsafe root!
        for level in 0..<levels {
            let entry = unsafe Self.entry(node, leaf, level, levels)
            var next = unsafe entry.load(as: UInt.self)
            if next == 0 {
                let made = level == levels - 1
                    ? unsafe Memory.allocate(bytes: ChunkedArrays.pageSize)
                    : unsafe Self.directory()
                guard let block = unsafe made else { return false }
                next = UInt(bitPattern: block)
                unsafe entry.storeBytes(of: next, as: UInt.self)
            }
            unsafe node = UnsafeMutableRawPointer(bitPattern: next)!
        }
        return true
    }

    /// The address of element `index` (its leaf allocated).
    /// Unchecked arithmetic: `index` is below `count`, whose elements are
    /// all in memory, so no product passes the address space.
    @inline(__always)
    private func slot(_ index: Int) -> UnsafeMutableRawPointer {
        let stride = max(MemoryLayout<Element>.stride, 1)
        var node = unsafe root.unsafelyUnwrapped
        guard levels > 0 else { return unsafe node + index &* stride }
        let leaf = index &>> Self.leafShift
        var shift = ChunkedArrays.fanoutShift &* (levels &- 1)
        while shift >= 0 {
            let at = (leaf &>> shift) & (ChunkedArrays.fanout &- 1)
            let next = unsafe (node + at &* MemoryLayout<UInt>.stride).load(as: UInt.self)
            unsafe node = UnsafeMutableRawPointer(bitPattern: next).unsafelyUnwrapped
            shift &-= ChunkedArrays.fanoutShift
        }
        return unsafe node + (index & (Self.perLeaf &- 1)) &* stride
    }

    private static func freeTree(_ node: UnsafeMutableRawPointer, _ levels: Int, _ leafBytes: Int) {
        guard levels > 0 else {
            unsafe Memory.free(node, bytes: blockSize(leafBytes))
            return
        }
        for i in 0..<ChunkedArrays.fanout {
            let child = unsafe (node + i * MemoryLayout<UInt>.stride).load(as: UInt.self)
            if child != 0 { unsafe freeTree(UnsafeMutableRawPointer(bitPattern: child)!, levels - 1, leafBlockBytes) }
        }
        unsafe Memory.free(node, bytes: ChunkedArrays.pageSize)
    }
}
