// SPDX-License-Identifier: BSD-3-Clause

// The core over a Mali GPU's command streams (D174 sections 2 and 5;
// gpucore(2)): memory, images and pipelines on MaliCore (the command-stream
// builder, descriptors and recipes of graphics/mali), the compiler's Valhall
// backend (graphics/compiler) for SPIR-V, and the `csf` capset's client
// through `MaliTransport`. Execute.swift runs a list.
//
// What it does and what it refuses (each refusal says so in words) is
// gpucore(2)'s.
//
// At most two submissions are on the GPU: `submit` waits for the one before
// the last. Each step waits on the GPU for the one before it (the chain), so
// the lists need no ordering between the render and compute groups. Copies,
// blits, fills and clears with no draw are compute kernels of the GPU's
// (Transfers.swift), in order with its passes.

import GPUCore

#if canImport(MaliCore)
  import MaliCore
#endif
#if canImport(ValhallBackend)
  import ValhallBackend
#endif

/// A table of records, whose index (plus one) is the handle a client holds.
struct Slots<T> {
  var items: [T?] = []
  var free: [Int] = []

  mutating func insert(_ t: T) -> UInt64 {
    if let i = free.popLast() {
      items[i] = t
      return UInt64(i + 1)
    }
    items.append(t)
    return UInt64(items.count)
  }

  subscript(handle: UInt64) -> T? {
    guard handle >= 1, Int(handle) <= items.count else { return nil }
    return items[Int(handle) - 1]
  }

  mutating func remove(_ handle: UInt64) -> T? {
    guard handle >= 1, Int(handle) <= items.count, let t = items[Int(handle) - 1] else { return nil }
    items[Int(handle) - 1] = nil
    free.append(Int(handle) - 1)
    return t
  }

  var all: [T] { items.compactMap { $0 } }
}

/// A buffer bound in the VM.
final class Region {
  let buffer: any MaliBuffer
  let address: UInt64
  let size: Int
  /// Whether the CPU maps it cached (results it reads: readback memory, and the images the GPU draws into that the
  /// CPU only reads), and the last timeline value whose submission may have written it: until that value is seen
  /// reached and the region maintained, the CPU's cache may hold lines the GPU has since changed.
  let cached: Bool
  var writtenBy: UInt64 = 0
  /// A sparse resource's flags: the region is an address range whose pages `bindSparse` maps (its buffer a `SparseRange`).
  var sparse = SparseFlags()
  /// Part of a chunk of the arena (Arena.swift): nothing of its own to unbind or let go of.
  let transient: Bool
  /// The chunk it is a slice of (Pool.swift), and is given back to.
  let pool: RegionPool.Chunk?
  init(buffer: any MaliBuffer, address: UInt64, size: Int, transient: Bool = false, pool: RegionPool.Chunk? = nil) {
    self.pool = pool
    self.buffer = buffer
    self.address = address
    self.size = size
    self.transient = transient
    cached = buffer.cpuCached
  }
}

/// A linear image: its memory, and where its rows are. A sampled image's region ends with its plane descriptor
/// (`planeAt`, what a texture descriptor's surface array points at), written when the image is made.
final class ImageRecord {
  /// The image's pages: its own, or (a placed image) a slice of its memory's, from `place`.
  var region: Region
  /// A placed image: the bytes it takes of its memory, and the memory's region, kept while it is placed there.
  var placedBytes: Int?
  var parent: Region?
  let descriptor: ImageDescriptor
  let rowStride: Int
  let layout: ImageLayout
  let planeAt: Int?
  /// The image's planes: one for a colour format, and one for each aspect of a depth or stencil format (`layout` is the first).
  var planes: [AspectPlane] = []
  /// Where `planeAt` is: the image's own region, or (a sparse image, whose region has no pages of its own) a region of its own.
  var planeRegion: Region?
  /// A colour target's CRC table (valhall 08 section 8.6: transaction elimination), its row stride, and the counter that a write of
  /// the image by anything but a pass that checks the table changes, so no checksum stored before matches.
  var crc: (region: Region, rowStride: Int)?
  var crcCounter: UInt16 = 1
  func invalidateCRC() { if crc != nil { crcCounter &+= 1 } }
  init(region: Region, descriptor: ImageDescriptor, rowStride: Int, layout: ImageLayout, planeAt: Int?) {
    self.region = region
    self.descriptor = descriptor
    self.rowStride = rowStride
    self.layout = layout
    self.planeAt = planeAt
  }
}

extension PixelFormat {
  /// The texture unit's format for the image's first plane, nil for one it isn't given here.
  var texelFormat: TexelFormat? { texelFormat(aspect: firstAspect) }

  /// The render target's format, for the formats it can be.
  var colourFormat: ColourFormat {
    switch self {
    case .rgba8: .rgba8
    case .bgra8: .bgra8
    case .bgra8srgb: .bgra8srgb
    case .r8: .rgba8  // never a target (makeImage refuses it)
    default:
      if let f = integerColour {
        .integer(f)
      } else if let p = packedColour {
        .packed(p)
      } else {
        .rgba8  // anything else is never a target (makeImage refuses it)
      }
    }
  }

  /// The 16-bit packed colour format of a render target (valhall 05 sections 5.2.2.1 and 5.3.6): the channel each field holds from the
  /// least significant (0 red, 1 green, 2 blue, 3 alpha), which the target's swizzle writes back. The two formats whose alpha is the
  /// least significant bit have no hardware pairing (05 section 5.2.2.1), so they are never a target.
  var packedColour: PackedColour? {
    switch self {
    case .r5g6b5: PackedColour(shape: .rgb565, stored: [2, 1, 0])
    case .b5g6r5: PackedColour(shape: .rgb565, stored: [0, 1, 2])
    case .a4b4g4r4: PackedColour(shape: .rgba4444, stored: [0, 1, 2, 3])
    case .a4r4g4b4: PackedColour(shape: .rgba4444, stored: [2, 1, 0, 3])
    case .b4g4r4a4: PackedColour(shape: .rgba4444, stored: [3, 0, 1, 2])
    case .r4g4b4a4: PackedColour(shape: .rgba4444, stored: [3, 2, 1, 0])
    case .a1b5g5r5: PackedColour(shape: .rgba5551, stored: [0, 1, 2, 3])
    case .a1r5g5b5: PackedColour(shape: .rgba5551, stored: [2, 1, 0, 3])
    default: nil
    }
  }

  /// The raw render target format of a pure integer colour format (valhall 05 section 5.3.6), nil for any other.
  var integerColour: IntegerColour? {
    switch self {
    case .r8uint: IntegerColour(components: 1, bits: 8, isSigned: false)
    case .r8sint: IntegerColour(components: 1, bits: 8, isSigned: true)
    case .rg8uint: IntegerColour(components: 2, bits: 8, isSigned: false)
    case .rg8sint: IntegerColour(components: 2, bits: 8, isSigned: true)
    case .rgba8uint: IntegerColour(components: 4, bits: 8, isSigned: false)
    case .rgba8sint: IntegerColour(components: 4, bits: 8, isSigned: true)
    case .r16uint: IntegerColour(components: 1, bits: 16, isSigned: false)
    case .r16sint: IntegerColour(components: 1, bits: 16, isSigned: true)
    case .rg16uint: IntegerColour(components: 2, bits: 16, isSigned: false)
    case .rg16sint: IntegerColour(components: 2, bits: 16, isSigned: true)
    case .rgba16uint: IntegerColour(components: 4, bits: 16, isSigned: false)
    case .rgba16sint: IntegerColour(components: 4, bits: 16, isSigned: true)
    case .r32uint: IntegerColour(components: 1, bits: 32, isSigned: false)
    case .r32sint: IntegerColour(components: 1, bits: 32, isSigned: true)
    case .rg32uint: IntegerColour(components: 2, bits: 32, isSigned: false)
    case .rg32sint: IntegerColour(components: 2, bits: 32, isSigned: true)
    case .rgba32uint: IntegerColour(components: 4, bits: 32, isSigned: false)
    case .rgba32sint: IntegerColour(components: 4, bits: 32, isSigned: true)
    case .r32float: IntegerColour.float32(components: 1)
    case .rg32float: IntegerColour.float32(components: 2)
    case .rgba32float: IntegerColour.float32(components: 4)
    case .rgb10a2uint: IntegerColour.packed1010102()
    case .rgb10a2sint: IntegerColour.packed1010102(isSigned: true)
    default: nil
    }
  }
}

/// The device's one heap as a resource table has it: the samplers first, then the textures. A shader names an
/// entry by its place in the table, so a binding's handle is its array's first entry.
enum Heap {
  static let samplerSlots = 4096
  static let textureSlots = 4096
  /// The storage images' own array, table 2 (their handles are `handle(table: 2, index: slot)`).
  static let storageSlots = 1024
  static let storageBase = 0
  /// The texel buffers' arrays follow the storage images in table 2 (MaliTexelBuffers.swift): bindings 3 and 4 of the heap.
  static let texelBufferSlots = 1024
  static let storageTexelBufferSlots = 1024
  static let texelBufferBase = storageSlots
  static let storageTexelBufferBase = storageSlots + texelBufferSlots
  static let samplerBase = 0
  static let textureBase = samplerSlots
  static let entryWords = 8
}

/// A set of queries: a 64-bit word each.
final class QueryRecord {
  let region: Region
  let kind: QueryKind
  let count: Int
  init(region: Region, kind: QueryKind, count: Int) {
    self.region = region
    self.kind = kind
    self.count = count
  }
}

/// A draw's pipeline state and blends as a pipeline, the pass's dynamic values (their version), its size and the blend constants
/// made them.
struct DrawCache {
  var pipeline: UInt64
  var version: Int
  var width: Int
  var height: Int
  var constants: BlendConstants
  var state: DrawPipelineState
  var blend: BlendDescriptor
  var extra: [BlendDescriptor]
  var shaders: [Int: [UInt64]]
  /// A draw of this pipeline and state (its shared part is the next draw's, `PassDraw(sharingState:)`), the pass of the plan it
  /// was checked against (`planPass`), and whether it samples the heap.
  var template: PassDraw? = nil
  var pass = -1
  var heapDraw = false
  /// The template's `state.minimumVertices` (read here, not through the draw's accessor, which allocates its frame outside MaliCore).
  var minimumVertices = 0
}

enum PipelineRecord {
  case compute(ComputeShader, FauLayout)
  case graphics(vertex: VertexShader, fragment: FragmentShader, format: PixelFormat, blend: BlendDescriptor, state: GraphicsState)
}

/// Where a submission spent the CPU's time, in nanoseconds of the system's clock (`MaliDevice.lastProfile`).
public struct SubmitProfile: Sendable, Equatable {
  /// Turning the list into steps (validation included).
  public var planNanoseconds: UInt64 = 0
  /// The whole of `submit`, from its call to its return.
  public var totalNanoseconds: UInt64 = 0
  /// The transport's submits (the call to the driver).
  public var submitNanoseconds: UInt64 = 0
  /// The CPU's waits inside the submission, for a step before it submits the next.
  public var waitNanoseconds: UInt64 = 0
  /// Of the plan, the draws' (each draw's state); of the layout, the render pass recipe's (`RenderPass.build`) and the copy of
  /// its bytes into the GPU's memory.
  public var drawNanoseconds: UInt64 = 0
  public var recipeNanoseconds: UInt64 = 0
  public var copyNanoseconds: UInt64 = 0
  /// The steps, the transport's submits, and the buffers made for the submission (each a call to the driver to make and one to bind).
  public var steps = 0
  public var submits = 0
  public var buffers = 0
  public init() {}
  /// What is left of the total: laying out the steps' memory and streams.
  public var buildNanoseconds: UInt64 { totalNanoseconds &- planNanoseconds &- submitNanoseconds &- waitNanoseconds }
}

public final class MaliDevice: GPUDevice, GPUQueue {
  public let name: String
  public let backend = "mali"
  var baseLimits = DeviceLimits()
  var calibrated = false
  /// What the device can do. Timestamps need the counter's period: the GPU's counter runs at the CPU's architected counter's
  /// frequency (CNTFRQ_EL0, valhall 16 section 16.8.5), and where that reads 0 the period is measured
  /// (`calibrateTimestamps`), so the first read of the limits then runs two small streams on the GPU; a GPU whose counter
  /// can't be read has no timestamp queries.
  public var limits: DeviceLimits {
    calibrate()
    return baseLimits
  }

  func calibrate() {
    guard !calibrated else { return }
    calibrated = true
    let hertz = transport.counterFrequency()
    if hertz > 0 {
      baseLimits.features.timestampQueries = true
      baseLimits.timestampPeriodPicoseconds = 1_000_000_000_000 / hertz
    } else if let period = calibrateTimestamps() {
      baseLimits.features.timestampQueries = true
      baseLimits.timestampPeriodPicoseconds = period
    }
  }
  let transport: any MaliTransport
  let vm: UInt32
  let userRange: UInt64
  var nextAddress: UInt64 = 0x10_0000
  /// Ranges below `nextAddress` that regions gave back, in address order.
  var freeRanges: [(address: UInt64, size: UInt64)] = []
  var memories = Slots<Region>()
  var images = Slots<ImageRecord>()
  /// The colour images of passes that draw into depth or stencil alone (`scratchTarget`).
  var scratchTargets: [(width: Int32, height: Int32, layers: UInt32, samples: UInt32, image: GPUImage)] = []
  var pipelines = Slots<PipelineRecord>()
  /// The blend shaders made so far, by what they compute (09 section 9.10): one program for every draw and pipeline that needs it.
  var blendShaders: [(spec: BlendShaderSpec, shader: BlendShader)] = []
  var rule = TimelineRule()
  /// A fault, a reset or the driver ended this context (`lose`).
  var isLost = false
  /// The submissions whose steps the chain has not yet been seen past: their signal and the chain's count after them;
  /// and the last signal it was.
  var chainEnds: [(signal: UInt64, chain: UInt64)] = []
  var stepsRanTo: UInt64 = 0
  /// The furthest value `wait` saw reached on the chain.
  var reached: UInt64 = 0
  /// Readback maintenance: the last value a written region owes it at, the value it was last done at, and the value
  /// for which every cached region is already marked.
  var lastWrite: UInt64 = 0, maintained: UInt64 = 0, writtenAllBy: UInt64 = 0
  /// The images the plan's transfers write, and the first step of each transfer.
  var dirtied: [(step: Int, image: ImageRecord)] = []
  /// The heap's descriptors as the client has written them: the samplers' words, and the textures' up to the highest
  /// one written. A draw gets a copy.
  var samplerWords = [UInt32](repeating: 0, count: Heap.samplerSlots * Heap.entryWords)
  var textureWords: [UInt32] = []
  /// The storage images' descriptors (table 2), up to the highest slot written.
  var storageWords: [UInt32] = []
  /// Counts of the changes to the heap and to the storage table, and the copies the GPU last read of each: a pass or a
  /// dispatch is given the copy that stands while nothing has been written since.
  var heapGeneration = 0
  /// One past the highest sampler slot written.
  var samplerHigh = 0
  var storageGeneration = 0
  var heapCopy: (region: Region, generation: Int)?
  var storageCopy: (region: Region, generation: Int)?
  /// What the last draws of a few pipelines made (Execute.swift's appendDraw), and the count of changes to a pass's dynamic
  /// values (each `set` command, each pass) that says whether it still holds.
  var drawCache: [DrawCache] = []
  var dynVersion = 0
  /// Counts the passes planned, so a draw's template is used only in the pass whose targets it was checked against.
  var planPass = 0
  /// The heap's handles a draw's FAU block names: with the textures and samplers, and without.
  let bindingHandles: (heap: [BindingHandle], none: [BindingHandle]) = {
    var storage: [BindingHandle] = []
    for (binding, base) in [(2, Heap.storageBase), (3, Heap.texelBufferBase), (4, Heap.storageTexelBufferBase)] {
      storage.append(BindingHandle(set: 0, binding: binding, handle: ResourceTable.handle(table: DescriptorHeap.storageTableNumber, index: base)))
    }
    let heap = [
      BindingHandle(set: 0, binding: 0, handle: DescriptorHeap.handle(index: Heap.textureBase)),
      BindingHandle(set: 0, binding: 1, handle: DescriptorHeap.handle(index: Heap.samplerBase)),
    ]
    return (heap + storage, storage)
  }()
  /// The submissions' memory (Arena.swift), and the steps' thread storage and workgroup memory.
  var arena = TransientArena()
  /// The small regions' shared buffers (Pool.swift).
  var pool = RegionPool()
  /// The zeros after every range bound (Tail.swift), made with the first.
  var tail: (any MaliBuffer)?
  /// A test's: told of each region as it goes back, before it is unmapped or used again.
  var onGiveBack: ((Region) -> Void)?
  var threadStorage: Region?
  var workgroupStorage: Region?
  /// The sample patterns' table every pass points at (Execute.swift's `sampleTable`).
  var samplePatterns: Region?
  /// The steps chained on the GPU (StepChain): a 64-bit sync object every step adds one to when it is done, and the count
  /// the CPU has submitted, which it reaches once they all are.
  var chainRegion: Region?
  var chainValue: UInt64 = 0
  /// The queue the last step submitted ended on (its signalling stream's): the next step's stream on that queue needs no wait.
  var chainQueue: UInt32?
  /// The timeline value of the submission before the last: a submission is laid out while the one before it runs, and
  /// waits for the one before that.
  var previousSignal: UInt64 = 0
  /// The plane arrays of the slots whose views are not the whole image of a colour format.
  var textureArrays: [Region?] = []
  var storageArrays: [Region?] = []
  /// The timeline, and the sync the passes of one submission signal between themselves.
  let timeline: UInt32
  let stepSync: UInt32
  var stepValue: UInt64 = 0
  /// The one group: queue 0 the vertex and tiler work, queue 1 the fragment work, queue 2 compute (dispatches, transfers and
  /// timestamps); a list's steps are ordered on them through the chain, with no wait of the CPU's.
  var renderGroup: UInt32?
  /// The priority the group is made at (D198; `requestPriority`).
  var groupPriority = GPUPriority.medium
  /// The colour targets of the pass `plan` is on (the draws are checked against them).
  var planTargets: [ImageRecord] = []
  /// The size of the pass `plan` is on: its attachments' views' level.
  var planSize = (width: 0, height: 0)
  /// The tiler's memory, made with the first pass and kept: the heap context (zero, 4 KiB), the first chunk and the
  /// geometry buffer (the context and chunk are the firmware's to keep between passes).
  /// The group's one tiler heap descriptor (07 section 7.4): written once, then the hardware's.
  var heapDescriptorRegion: Region?
  var tilerHeap: (context: Region?, chunk: Region?, geometry: Region)?
  /// The driver's growing tiler heap (Transport.createTilerHeap), where it has one: then the heap context and chunk are its own and
  /// `tilerHeap` holds the geometry buffer alone.
  var driverHeap: (handle: UInt32, context: UInt64, chunk: UInt64)?
  /// The most chunks the tiler heap grows to (panthor 08 section 8.3.1); a pass whose lists need more is rendered a part at a
  /// time (IncrementalRender). Set before the device's first pass (which makes the heap), a test can make the maximum small.
  public var tilerMaxChunks: UInt32 = 128
  static let tilerTargetInFlight: UInt32 = 8
  static let tilerChunkBytes: UInt64 = 8 << 20
  /// The ring of each of the group's queues: a job is a 128-byte sequence of the kernel's (panthor 07 section 7.4.4).
  static let ringBytes: UInt32 = 16384
  /// Whether a group's queues have had their slot state set (the first stream of each does).
  var renderStarted = false
  /// The compute queue's slot state is set (any first stream does it), and its compute resource requested (a dispatch's).
  var computeSlotsReady = false
  var computeResourceRequested = false
  var queries = Slots<QueryRecord>()
  /// The shaders of `clearAttachments` (ClearAttachments.swift), made at first use.
  /// The frame shaders that load a target (Execute.swift's `frameShader`): colour, depth and stencil, single and multisampled.
  var frameShaders: [Int: FragmentShader] = [:]
  var clearPrograms: (vertex: VertexShader, layered: VertexShader, fragments: [FragmentShader])?
  var clearIntegerPrograms: [FragmentShader]?
  /// The clear's vertex shader for each view mask a multiview pass has cleared in, made at first use.
  var clearMultiview: [(mask: UInt32, vertex: VertexShader)] = []
  /// The transfers' compute kernels (Transfers.swift), compiled at first use, by `TransferKernel`'s raw value.
  var transferPrograms: [Int: (shader: ComputeShader, layout: FauLayout)] = [:]
  /// Host tests only: called for each transfer kernel as it is launched (its root pointer, grid and own heap), so a test can run it
  /// on the interpreter over the fake transport's memory.
  var transferKernelRan: ((TransferKernel, UInt64, Dim3, (address: UInt64, bytes: Int)?) -> Void)?
  /// Bits of every draw's flags 0 to set and to clear, for probes of the hardware (gpu-test's, loinnir-test's).
  public var probeFlags0: (or: UInt32, clear: UInt32) = (0, 0)
  /// A probe of the hardware: after a pass with occlusion queries the fragment queue loads the first report through the GPU
  /// and stores what it read in memory the CPU then reads (`probeReadbackWords`), to tell a lost update from a missing flush.
  public var probeQueryReadback = false
  /// A probe of the hardware: the fragment queue does not zero the reports (the CPU did, at the query set's making).
  public var probeSkipQueryZero = false
  /// A probe of the hardware: passes hand back only their last tiler context's chunks (07 section 7.10's leak).
  public var probeFinishLastContextOnly = false
  /// A probe: every pass that can render incrementally does (its frame shaders and handler laid out, on the two-queue layout),
  /// whatever its size.
  public var probeIncrementalAlways = false
  /// What a draw of the last pass of more than 4096 draws took of the pass's block, with a margin (the next such pass reserves it).
  var bytesPerDrawInBigPasses = 256
  /// How many passes ran with a tiler-OOM handler registered (what the device lays out; the count of handler runs is the
  /// firmware's).
  public var incrementalPasses = 0
  /// The word the handlers count their runs in (a region of the device's: 4 bytes, made with the first such pass).
  var incrementalCounter: Region?
  /// How many times the firmware ran a tiler-OOM handler: a pass the heap could not hold, rendered in parts. Read after the work
  /// that ran them is done.
  public var incrementalRuns: UInt32 {
    guard let r = incrementalCounter else { return 0 }
    if r.cached { r.buffer.cleanInvalidate() }
    return unsafe r.buffer.pointer.load(as: UInt32.self)
  }
  /// A probe of a pass's own time: each pass stores the timestamps of `PassStamp` as its streams run, in the chain's buffer; the
  /// last pass's are `passStamps` once it is done.
  public var probePassStamps = false
  var recipeCount = 0
  /// A probe of the kernel's flush before each job: this token (nonzero: one that has long passed, so the flush is skipped) on every
  /// job of a submission after the first, or on the first too.
  public var probeFlushToken: UInt32 = 0
  public var probeFlushTokenFirstJob = false
  /// The last probed pass's timestamps, by `PassStamp` (the GPU's counter), or empty.
  public var passStamps: [UInt64] {
    guard probePassStamps, let c = chainRegion else { return [] }
    var out: [UInt64] = []
    for k in 0..<PassStamp.allCases.count { out.append(unsafe c.buffer.pointer.load(fromByteOffset: Self.stampsOffset + 8 * k, as: UInt64.self)) }
    return out
  }
  static let stampsOffset = 64
  /// Zero stamp `k` of the probe (a single-queue pass leaves its fragment stream's at zero).
  public func clearPassStamp(_ k: Int) {
    guard let c = chainRegion else { return }
    unsafe c.buffer.pointer.storeBytes(of: UInt64(0), toByteOffset: Self.stampsOffset + 8 * k, as: UInt64.self)
  }
  /// The tiler heap's memory as the GPU left it, for a check that a pass hands back what it used: the heap context's eight words
  /// and the first chunk's 64-byte header (nil before the first pass).
  public var probeHeapWords: [UInt32]? {
    guard let t = tilerHeap, let context = t.context, let chunk = t.chunk else { return nil }
    var out: [UInt32] = []
    for i in 0..<8 { out.append(unsafe context.buffer.pointer.load(fromByteOffset: 4 * i, as: UInt32.self)) }
    for i in 0..<16 { out.append(unsafe chunk.buffer.pointer.load(fromByteOffset: 4 * i, as: UInt32.self)) }
    return out
  }
  /// Probes of the scissor array (valhall 06 section 6.2 leaves open what its length field counts and what an index past it does):
  /// the field's value for every draw with one, and the box (min x, min y, max x, max y) of the 256 entries past the pipeline's count.
  public var probeScissorArrayLength: Int?
  public var probeScissorArrayFill: (Int, Int, Int, Int)?
  /// `DrawPipelineState.scissorProbe` for every draw. More than one viewport stays off (`multiViewport` false, `maxViewports` 1): a
  /// vertex shader that writes ViewportIndex takes its transform from the draw's table by the index (valhall 14 section 14.3.7), but
  /// the scissor array that would cut each primitive by its viewport's scissor (06 section 6.2, inferred) raised DATA_INVALID_FAULT
  /// on the G720 in every form these probes make, and its enable bit changed nothing (D174).
  public var probeScissorMode = 0
  /// The last render pass's block (address, bytes) and its streams (address, bytes), for a probe to place a fault's words.
  public var probeLastPass: (block: UInt64, bytes: Int, streams: [(UInt64, Int)])?
  /// For the scissor probes: every draw's viewports and scissors (x, y, width, height), past what the core lets a list set while
  /// `multiViewport` is off.
  public var probeViewports: [(Int, Int, Int, Int)]?
  public var probeScissors: [(Int, Int, Int, Int)]?
  /// The last render pass's draws: each one's descriptor and memory addresses by name, for a probe to place a fault's words.
  public var probeLastDraws: [[(String, UInt64)]] = []
  /// Scissor probe 6's array (at an address whose bits 31:0 are zero).
  var probeArrayRegion: Region?
  /// Whether the memory of occlusion query sets made from now on is mapped cacheable for the GPU.
  public var probeQueryCacheable = true
  var queryReadbackRegion: Region?
  /// What the GPU read from the first report of the last pass with queries, once the pass has finished.
  public var probeReadbackReport: UInt64? {
    guard let r = queryReadbackRegion else { return nil }
    let low = unsafe r.buffer.pointer.load(fromByteOffset: 0, as: UInt32.self)
    let high = unsafe r.buffer.pointer.load(fromByteOffset: 4, as: UInt32.self)
    return UInt64(low) | UInt64(high) << 32
  }
  /// Where the last submission spent the CPU's time (`submit`, to its return): what a benchmark reads to say where a frame goes.
  public internal(set) var lastProfile = SubmitProfile()
  /// Whether images that qualify are AFBC (`afbcEligible`): on by default; off, every image is linear (a probe, a fallback).
  public var afbc = true
  /// Whether sampled colour images made from now on are in 64 KiB tiles (`tiledEligible`): on.
  public var tiledTextures = true
  /// Whether a submission's streams of one queue are one job (Execute.swift's `oneJobAQueue`): on; off, a job a stream (the host
  /// tests read each).
  public var mergesQueueJobs = true
  /// Whether a pass is one stream on one queue, the tiling and then the fragment work, waiting on the tiling's slot (MaliCore's
  /// `.singleQueue` layout; on) rather than a stream on each of two queues and a sync object between them (off). On the board one
  /// stream starts its work sooner, tiles sooner and hands to its fragment work with no wait between queues: glmark2's ideas
  /// went from 870 to 984 frames a second and desktop's shadow from 2261 to 2725. Set before the first submission (the queues are
  /// started for it).
  public var singleQueuePasses = true
  /// Whether `wait` for the last value submitted watches the chain's word in memory before it waits on the timeline (on), and for
  /// how long.
  public var spinsForCompletion = true
  static let spinNanoseconds: UInt64 = 1_000_000
  /// Whether colour targets made from now on have CRC tables (transaction elimination): on by default.
  public var crcTables = true
  /// Whether `lastProfile`'s times are taken (a benchmark's): off, the clock is not read and the times stay 0.
  public var profiling = false
  /// The clock for `lastProfile`, read only while `profiling`.
  func clock() -> UInt64 { profiling ? transport.nanoseconds() : 0 }
  /// What a submission made and freed, released once the timeline reaches its value.
  var retired: [(value: UInt64, regions: [Region])] = []
  let computeLimits: ComputeLimits?

  public init(transport: any MaliTransport) throws(GPUError) {
    self.transport = transport
    let info = transport.info
    name = info.name
    let made = try transport.createVM()
    vm = made.id
    userRange = made.userRange
    timeline = try transport.createSync()
    stepSync = try transport.createSync()
    if let t = info.maxThreads, let w = info.maxWorkgroupSize, let f = info.threadFeatures {
      computeLimits = ComputeLimits(maxThreads: t, maxWorkgroupSize: w, threadFeatures: f, shaderPresent: info.shaderPresent)
    } else {
      computeLimits = nil
    }
    var l = DeviceLimits()
    // The features this starts from; the `enable` calls below add the rest.
    l.maxImageDimension = 4096
    l.features.sampledImages = true
    l.features.multipleDrawsPerPass = true
    l.heapTextures = UInt32(Heap.textureSlots)
    l.heapSamplers = UInt32(Heap.samplerSlots)
    l.features.indexedDraw = true
    l.features.indirectDraw = true
    l.features.indirectDispatch = true
    // Occlusion counts accumulate in the GPU's caches, so a query set's memory is mapped cacheable for the GPU (a count in
    // write-combining memory stays 0); with it the counter mode counts the samples (768 for 768 pixels).
    l.features.occlusionQueries = true
    l.features.loadAttachments = true
    // A clear inside a pass is a draw of it (ClearAttachments.swift).
    l.features.clearAttachments = true
    l.features.storageImages = true
    // A window's frames are scanout images whose own pages the window maps (Import.swift's `exportWindowHandle`), so a
    // frame is never staged.
    l.features.presentDirect = true
    l.heapStorageImages = UInt32(Heap.storageSlots)
    // 32-bit atomics on memory and storage images, which are mapped cacheable for the GPU (an atomic in write-combining memory
    // raises GPU_CACHEABILITY_FAULT and does nothing); judged by loinnir-test on the board. The 64-bit ones wait for the
    // compiler's 64-bit integers to be claimed and judged.
    l.features.shaderAtomic32 = true
    l.features.shaderImageAtomics = true
    // Texel buffers: Buffer descriptors in table 2 after the storage images (MaliTexelBuffers.swift); `enableTexelBuffers` fills the limits.
    // The fixed function of the pipeline (PipelineMapping.swift; valhall 06, 08, 09).
    l.features.depth = true
    l.features.stencil = true
    l.features.cullModes = true
    l.features.rasterizerDiscard = true
    // Blend: the fixed-function stage does an equation of one multiplier; a blend shader (valhall 09 section 9.9, made by the compiler and
    // placed in the pass's block) does the rest: minimum and maximum, the saturated source alpha, constants that differ between
    // channels, dual-source blending and logic operations.
    l.features.generalBlend = true
    l.features.dualSourceBlend = true
    l.features.logicOps = true
    l.features.extendedTopologies = true
    l.features.primitiveRestart = true
    l.features.dynamicState = true
    // Every draw has its own descriptors (the draw's flags, the depth and stencil descriptor, the blend descriptors and their shaders),
    // so each state a command sets is laid over the pipeline's when the draw is made (`GraphicsState.applying`).
    l.features.dynamicStates = .extended
    l.features.multipleColorAttachments = true
    l.features.independentBlend = true
    l.maxColorAttachments = 8
    l.features.depthBias = true
    l.features.depthClamp = true
    l.features.wideLines = true
    l.maxLineWidth = PipelineMapping.maxLineWidth
    for f in [PixelFormat.depth16, .depth32f, .stencil8, .depth24stencil8, .depth32fstencil8] {
      var c = FormatCapabilities()
      c.depthTarget = true
      l.setFormat(f, c)
    }
    // The formats it has: sampled, filtered, drawn into and blended in light, except the one-channel r8, which it only samples.
    // The sRGB format is a view the texture unit decodes, not one a shader's stores encode, so it has no storage.
    var withStorage = FormatCapabilities.colorTarget
    withStorage.storage = true
    for f in [PixelFormat.rgba8, .bgra8] { l.setFormat(f, withStorage) }
    l.setFormat(.bgra8srgb, .colorTarget)
    var sampledOnly = withStorage
    sampledOnly.renderTarget = false
    sampledOnly.blendable = false
    l.setFormat(.r8, sampledOnly)
    // The one-channel 8 and 16-bit integer formats, as storage images only (a shader's `ST_CVT` and `LD_TEX` convert them; the
    // texture unit's integer sampling and the render targets are not driven).
    var storageOnly = FormatCapabilities()
    storageOnly.storage = true
    for f in [PixelFormat.r8uint, .r8sint, .r16uint, .r16sint] { l.setFormat(f, storageOnly) }
    baseLimits = l
    installResourceCapabilities(&baseLimits)
    enableTexelBuffers()
    enableIntegerTargets()
    enablePackedFormats()
    enableMultisampling()
    enableLayers()
    enableMultiview()
    enableSparse()
    enableShaderCapabilities()
    enablePlaced()
  }

  /// The pure integer formats as colour attachments (valhall 05 section 5.3.7: renderable, blended through a shader): a raw tile
  /// (08 section 8.4.2) written Opaque, one sample a pixel. They are not blendable: the blender has no raw formats, and a partial
  /// write mask or a logic operation is a blend shader of the raw tile (`BlendDescriptor.integerPlanned`).
  func enableIntegerTargets() {
    let integers: [PixelFormat] = [
      .r8uint, .r8sint, .rg8uint, .rg8sint, .rgba8uint, .rgba8sint, .r16uint, .r16sint, .rg16uint, .rg16sint, .rgba16uint, .rgba16sint,
      .r32uint, .r32sint, .rg32uint, .rg32sint, .rgba32uint, .rgba32sint,
      // The 32-bit float formats are raw too (05 section 5.3.6), written whole or masked and never blended.
      .r32float, .rg32float, .rgba32float,
    ]
    for f in integers {
      var c = baseLimits.formats(f)
      c.renderTarget = true
      c.blendable = false
      baseLimits.setFormat(f, c)
    }
    // The packed 10:10:10:2 integer: sampled and drawn into, but no blit kernel stores it.
    var packed = FormatCapabilities()
    packed.sampled = true
    packed.renderTarget = true
    baseLimits.setFormat(.rgb10a2uint, packed)
    baseLimits.setFormat(.rgb10a2sint, packed)
  }

  /// The 16-bit packed colour formats (valhall 05 sections 5.2.2.1 and 5.3.6). Eight have a texel format and a tile buffer format:
  /// they are sampled, filtered, drawn into, blended in the tile (09 section 9.6.2) and the destination of a blit. The two whose alpha
  /// is the least significant bit (R5G5B5A1 and B5G5R5A1) have no pairing of format index and component order (05 section 5.2.2.1):
  /// the texture unit and the tile can't name them, so they are listed with nothing but the transfers (copies, fills and clears are
  /// the bytes, which need no format).
  func enablePackedFormats() {
    for f in [PixelFormat.r5g6b5, .b5g6r5, .r4g4b4a4, .b4g4r4a4, .a4r4g4b4, .a4b4g4r4, .a1r5g5b5, .a1b5g5r5] {
      baseLimits.setFormat(f, .colorTarget)
    }
    for f in [PixelFormat.r5g5b5a1, .b5g5r5a1, .rgba16uscaled, .rgba16sscaled] { baseLimits.setFormat(f, FormatCapabilities()) }
  }

  /// What the shader compiler does with SPIR-V that the device's shaders may use: demote to helper invocation and terminate
  /// invocation (a discard that keeps no helper), the integer dot products (plain arithmetic), a Workgroup variable cleared before
  /// the shader starts (a clear and a barrier at the entry), the Vulkan memory model (fences where an access says it makes its pointer
  /// available or visible), and subgroup operations on the warp's 16 lanes (the lanes are the consecutive local invocation
  /// indices, so a workgroup whose size is a multiple of 16 has only full subgroups, and the size can't differ).
  func enableShaderCapabilities() {
    baseLimits.features.shaderDemoteToHelperInvocation = true
    baseLimits.features.shaderTerminateInvocation = true
    baseLimits.features.shaderIntegerDotProduct = true
    baseLimits.features.shaderZeroInitializeWorkgroupMemory = true
    baseLimits.features.vulkanMemoryModel = true
    baseLimits.features.vulkanMemoryModelDeviceScope = true
    baseLimits.features.subgroupOperations = true
    baseLimits.features.subgroupSizeControl = true
    baseLimits.features.computeFullSubgroups = true
    baseLimits.subgroupSize = 16
  }

  /// Multisampling (valhall 08 section 8.3, 07 section 7.9): 2, 4, 8 and 16 samples, the patterns Vulkan's standard locations
  /// are; the render targets and the depth and stencil targets, sampled too (a fetch of a sample); resolves by the pass (the
  /// writeback's average) and by `resolveImage`; the sample mask, sample shading (binary, 06 section 6.9.4), alpha to coverage
  /// (the hardware's mapping) and alpha to one (a blend shader, 09 section 9.2.2).
  func enableMultisampling() {
    let all = SampleCounts(rawValue: 31)
    for f in [PixelFormat.rgba8, .bgra8, .bgra8srgb, .depth16, .depth32f, .stencil8, .depth24stencil8, .depth32fstencil8] {
      var c = baseLimits.formats(f)
      if c.renderTarget { c.renderSamples = all }
      if c.depthTarget { c.depthSamples = all }
      if c.sampled { c.sampledSamples = all }
      baseLimits.setFormat(f, c)
    }
    baseLimits.maxSamples = 16
    baseLimits.features.multisample = true
    baseLimits.features.resolveAttachments = true
    baseLimits.features.resolveImage = true
    baseLimits.features.depthStencilResolve = true
    baseLimits.features.sampleShading = true
    baseLimits.features.shaderSampleRateShading = true
    // Interpolation at an offset takes eight bits below the pixel, from its first corner to the last step before the next
    // (valhall 16 section 16.8.1, 12c.5.7: two signed 8.8 fixed-point words with the centre at 128).
    baseLimits.minInterpolationOffset = -0.5
    baseLimits.subPixelInterpolationOffsetBits = 8
    baseLimits.maxInterpolationOffset = 0.5 - 1.0 / 256
    baseLimits.features.alphaToCoverage = true
    baseLimits.features.alphaToOne = true
  }

  /// Passes of layers (valhall 08 section 8.12, 07 section 7.8): a descriptor group and a fragment run each, a tiler context for each
  /// eight, the draws issued once a context where the vertex stage writes Layer (`shaderViewportIndexLayer`), and the frame shaders
  /// reading each layer at its own (the frame argument).
  func enableLayers() {
    baseLimits.features.shaderViewportIndexLayer = true
  }

  /// Multiview (valhall 07 section 7.8.2): up to eight views in one tiler context, the vertex shader replicated for each view of the
  /// mask by the compiler, a descriptor group and a fragment run for each view.
  func enableMultiview() {
    baseLimits.features.multiview = true
    baseLimits.maxMultiviewViews = 8
  }

  deinit {
    try? wait(rule.lastSignalled)
    if let g = renderGroup { transport.destroyGroup(g) }
    if let t = tilerHeap { release([t.context, t.chunk, t.geometry, heapDescriptorRegion].compactMap { $0 }) }
    if let h = driverHeap { transport.destroyTilerHeap(h.handle) }
    release(arena.chunks.map { $0.region })
    if let c = chainRegion { release([c]) }
    if let c = incrementalCounter { release([c]) }
    if let h = heapCopy { release([h.region]) }
    if let h = storageCopy { release([h.region]) }
    for r in [threadStorage, workgroupStorage, samplePatterns] { if let r { release([r]) } }
    for r in retired { release(r.regions) }
    for r in memories.all { release([r]) }
    for i in images.all { release([i.region] + (i.planeRegion.map { [$0] } ?? []) + (i.crc.map { [$0.region] } ?? [])) }
    for q in queries.all { release([q.region]) }
    // Last, once every slice is back: the chunks the pool keeps.
    defer {
      release(pool.chunks.map { $0.region })
      if let t = tail { transport.destroyBuffer(t) }
    }
    for r in [queryReadbackRegion, probeArrayRegion] { if let r { release([r]) } }
    for r in textureArrays { if let r { release([r]) } }
    for r in storageArrays { if let r { release([r]) } }
    transport.destroySync(timeline)
    transport.destroySync(stepSync)
    transport.destroyVM(vm)
  }

  public var graphicsQueue: any GPUQueue { self }
  public var computeQueue: (any GPUQueue)? { nil }

  public var priority: GPUPriority { groupPriority }

  public var grantedPriorities: [GPUPriority] {
    let granted = transport.grantedPriorities
    return GPUPriority.allCases.filter { granted >> UInt32($0.rawValue) & 1 != 0 }
  }

  /// D198: the one group is made at this priority, so it is chosen before the first submit. The driver checks the right
  /// again when the group is made: a request here is refused early, for want of it, with the same error.
  public func requestPriority(_ priority: GPUPriority) throws(GPUError) {
    if priority == groupPriority { return }
    guard transport.grantedPriorities >> UInt32(priority.rawValue) & 1 != 0 else {
      throw .notPermitted("queue priority \(priority)")
    }
    if renderGroup != nil { throw .invalid("the queue priority is chosen before the first submit") }
    groupPriority = priority
  }

  // MARK: Memory

  /// The next address of the VM for `size` bytes, a page-aligned run; inside one 4 GiB window when `window`
  /// (workgroup memory is addressed by a 32-bit offset from its base). The `before` bytes in front of it are taken with it.
  func takeAddress(_ size: Int, before: UInt64 = 0, window: Bool = false, alignment: UInt64 = 4096) throws(GPUError) -> UInt64 {
    // A range given back first (the first that fits), so the VM's page tables, which the driver keeps, serve again.
    let bytes = UInt64(size)
    for (k, r) in freeRanges.enumerated() {
      var start = (r.address + before + alignment - 1) & ~(alignment - 1)
      if window && start >> 32 != (start + bytes - 1) >> 32 { start = ((start >> 32) + 1) << 32 }
      guard start + bytes <= r.address + r.size else { continue }
      freeRanges.remove(at: k)
      if start - before > r.address { giveBack(r.address, start - before - r.address) }
      if start + bytes < r.address + r.size { giveBack(start + bytes, r.address + r.size - start - bytes) }
      return start
    }
    var at = (nextAddress + before + alignment - 1) & ~(alignment - 1)
    if window && at >> 32 != (at + UInt64(size) - 1) >> 32 { at = ((at >> 32) + 1) << 32 }
    guard userRange == 0 || at + UInt64(size) <= userRange else { throw .outOfMemory("the GPU's address space") }
    nextAddress = at + UInt64(size)
    return at
  }

  /// A range of the VM no region uses any more, merged with its neighbours.
  func giveBack(_ address: UInt64, _ size: UInt64) {
    var lo = address, hi = address + size
    freeRanges.removeAll { r in
      guard r.address <= hi && lo <= r.address + r.size else { return false }
      lo = min(lo, r.address)
      hi = max(hi, r.address + r.size)
      return true
    }
    var at = 0
    while at < freeRanges.count && freeRanges[at].address < lo { at += 1 }
    freeRanges.insert((lo, hi - lo), at: at)
  }

  /// A buffer of at least `bytes`, mapped and bound; `gpuCacheable`, mapped cacheable for the GPU (panthor 04 section 4.7.3):
  /// a client's memory, a storage image's and an occlusion query set's, where shader atomics and the counters work. The CPU sees
  /// what the GPU wrote there after the stream's clean (`CSBuilder.cleanCachesForHost`), and the GPU what the CPU wrote since
  /// after the clean and invalidate that begins each job (the driver's ring); streams, descriptors and code stay uncached.
  ///
  /// A small one shares a buffer with others (Pool.swift) unless it is to be its `own`, as what another process is given must be.
  func makeRegion(_ bytes: Int, window: Bool = false, cpuCached: Bool = false, gpuCacheable: Bool = false, own: Bool = false)
    throws(GPUError) -> Region
  {
    let size = max((bytes + 4095) & ~4095, 4096)
    if !own && transport.buffersAreFew && size <= RegionPool.largest {
      return try pooled(size, RegionPool.Kind(window: window, cpuCached: cpuCached, gpuCacheable: gpuCacheable))
    }
    lastProfile.buffers += 1
    let buffer = try transport.createBuffer(size: size, cpuCached: cpuCached)
    let address: UInt64
    do throws(GPUError) {
      address = try placed(size, window: window) { (at: UInt64) throws(GPUError) in
        try transport.bind(vm: vm, buffer: buffer, address: at, gpuCacheable: gpuCacheable)
      }
    } catch {
      transport.destroyBuffer(buffer)
      throw error
    }
    return Region(buffer: buffer, address: address, size: buffer.size)
  }

  /// The tiler's memory, made on first use: the heap context and first chunk (the driver's growing heap where it has one, so a pass
  /// of many primitives that outgrows the first chunk is given more; else one chunk of our own that never grows, and a pass that
  /// outgrows it faults) and the geometry buffer.
  func tilerMemory() throws(GPUError) -> (context: UInt64, chunk: UInt64, geometry: UInt64) {
    if let t = tilerHeap {
      if let h = driverHeap { return (h.context, h.chunk, t.geometry.address) }
      return (t.context!.address, t.chunk!.address, t.geometry.address)
    }
    let geometry = try makeRegion(TilerContext.defaultGeometryUnits * 4096, gpuCacheable: false)
    if let h = transport.createTilerHeap(vm: vm, chunkBytes: Self.tilerChunkBytes, maxChunks: tilerMaxChunks,
                                         targetInFlight: Self.tilerTargetInFlight) {
      do { try makeHeapDescriptor(chunk: h.chunk) } catch {
        transport.destroyTilerHeap(h.handle)
        release([geometry])
        throw error
      }
      driverHeap = h
      tilerHeap = (nil, nil, geometry)
      return (h.context, h.chunk, geometry.address)
    }
    let context = try makeRegion(4096, gpuCacheable: false)
    let chunk = try makeRegion(Int(Self.tilerChunkBytes), gpuCacheable: false)
    // What the firmware expects zero: the heap context's descriptor and the chunk's header.
    var i = 0
    while i < 64 {
      context.buffer.store(UInt64(0), at: i)
      chunk.buffer.store(UInt64(0), at: i)
      i += 8
    }
    tilerHeap = (context, chunk, geometry)
    do { try makeHeapDescriptor(chunk: chunk.address) } catch {
      tilerHeap = nil
      release([context, chunk, geometry])
      throw error
    }
    return (context.address, chunk.address, geometry.address)
  }

  /// The heap descriptor, written once for every pass (valhall 07 section 7.4: the hardware keeps its bottom and top after, so a
  /// pass that wrote them afresh would take the allocation pointer back over memory an earlier pass still uses).
  func makeHeapDescriptor(chunk: UInt64) throws(GPUError) {
    let region = try makeRegion(4096, gpuCacheable: false)
    do { store(try TilerHeapDescriptor(chunkBytes: Self.tilerChunkBytes, firstChunk: chunk).words(), in: region, at: 0) } catch {
      throw .invalid("the tiler heap's descriptor")
    }
    heapDescriptorRegion = region
  }

  func release(_ regions: [Region]) {
    for r in regions where !r.transient {
      // Dirty lines the CPU holds must not be written back over what another buffer puts in these pages.
      if r.cached { r.buffer.cleanInvalidate() }
      onGiveBack?(r)
      if let c = r.pool {
        unpool(r, c)
        continue
      }
      displace(r.address, r.size)
      // A sparse resource's range has no buffer of its own: its pages are memory's, which the unbind let go of.
      if r.buffer is SparseRange { continue }
      transport.destroyBuffer(r.buffer)
    }
  }

  /// Hands `regions` back once the work submitted so far has finished.
  func retire(_ regions: [Region]) {
    retired.append((rule.lastSignalled, regions))
    reclaim()
  }

  /// The driver's timeline, not `completed`: a step the chain shows as run may still have its stream's last
  /// instructions ahead of it.
  func reclaim() {
    let done = transport.readSync(timeline)
    retired.removeAll { r in
      guard r.value <= done else { return false }
      release(r.regions)
      return true
    }
  }

  /// The cached regions the step of the submission signalling `value` may have written, whose lines in the CPU's cache
  /// are stale once it has run: a pass wrote its target; a dispatch may have written any memory.
  func gpuMayHaveWritten(_ step: Step, by value: UInt64) {
    if case .timestamp = step { return }
    if writtenAllBy == value { return }
    if case .render(let pass) = step {
      if pass.target.region.cached { pass.target.region.writtenBy = value }
      for e in pass.extra where e.image.region.cached { e.image.region.writtenBy = value }
      // A placed image's slice is never cached itself: its memory's lines are the CPU's to drop.
      if let p = pass.target.parent, p.cached { p.writtenBy = value }
      for e in pass.extra { if let p = e.image.parent, p.cached { p.writtenBy = value } }
    } else {
      writtenAllBy = value
      for r in memories.all where r.cached { r.writtenBy = value }
      for i in images.all where i.region.cached { i.region.writtenBy = value }
    }
    lastWrite = value
  }

  /// Cleans and invalidates the CPU's cache over each cached region written since the last time, now that the
  /// timeline is seen at `value`: the CPU reads what the GPU wrote. A region a later submission also writes is
  /// maintained again when its value is seen.
  func syncCached(upTo value: UInt64) {
    guard value > maintained, lastWrite > maintained else { return }
    for r in memories.all where r.cached && r.writtenBy > maintained { r.buffer.cleanInvalidate() }
    for i in images.all where i.region.cached && i.region.writtenBy > maintained { i.region.buffer.cleanInvalidate() }
    maintained = value
  }

  public func allocate(_ intent: MemoryIntent, bytes: Int) throws(GPUError) -> GPUMemory {
    guard bytes > 0 else { throw .invalid("an allocation of no bytes") }
    reclaim()
    // Readback memory is for the CPU to read: cached there, and maintained (syncCached).
    let region = try makeRegion(bytes, cpuCached: intent == .readback, gpuCacheable: true, own: intent == .shared)
    let handle = memories.insert(region)
    // The CPU's pointer where the intent allows it (the mapping is write-combining).
    return unsafe GPUMemory(handle: handle, address: region.address, pointer: intent == .device ? nil : region.buffer.pointer,
                            size: bytes, intent: intent)
  }

  public func free(_ memory: GPUMemory) {
    guard let region = memories.remove(memory.handle) else { return }
    retire([region])
  }

  // MARK: Images

  /// A scanout image's VMO for a display: rows of `width * 4` bytes, as the display reads them (the layer's stride is its
  /// width times four), where that is a multiple of 64 bytes.
  public func exportHandle(_ image: GPUImage) -> UInt64? {
    guard let r = images[image.handle], r.descriptor.usage.contains(.scanout), r.descriptor.format.bytesPerPixel == 4,
      r.rowStride == Int(r.descriptor.width) * 4
    else { return nil }
    return r.region.buffer.exportVMO()
  }

  public func destroy(_ image: GPUImage) {
    guard let record = images.remove(image.handle) else { return }
    retire([record.region] + (record.planeRegion.map { [$0] } ?? []) + (record.crc.map { [$0.region] } ?? []))
  }

  // MARK: The heap (MaliCore's textures land here)

  /// Stores 32-bit words into a region, a pair at a time (the words are an even number).
  func store(_ words: [UInt32], in region: Region, at offset: Int) {
    var i = 0
    while i + 1 < words.count {
      region.buffer.store(UInt64(words[i]) | UInt64(words[i + 1]) << 32, at: offset + 4 * i)
      i += 2
    }
  }

  /// A copy of the heap as it stands, in memory of the VM: the samplers, then the textures up to the highest written.
  func snapshotHeap(held: inout [Region]) throws(GPUError) -> Region {
    // The first sampler is the dummy every fetch of a plain image names (a compute shader's, `Heap.samplerBase`): where no sampler
    // was ever written it would be zero words, which the texture unit reads for a multisampled fetch (every sample but the first
    // read zero, and the first in one row of the image), so a plain nearest sampler stands in until one is.
    if samplerHigh == 0 { try writeSampler(UInt32(Heap.samplerBase), SamplerDescriptor(filter: .nearest)) }
    if let c = heapCopy, c.generation == heapGeneration { return c.region }
    // Only the samplers written are stored (and the first, the dummy): a slot nothing wrote is one no shader reads, so the gap before the
    // textures is left as the memory was.
    let region = try makeRegion((samplerWords.count + textureWords.count) * 4)
    store(Array(samplerWords[0..<max(samplerHigh, 1) * Heap.entryWords]), in: region, at: 0)
    store(textureWords, in: region, at: samplerWords.count * 4)
    // The copy it replaces is read by work submitted before; it goes once that is done.
    if let old = heapCopy { held.append(old.region) }
    heapCopy = (region, heapGeneration)
    return region
  }

  /// A storage image's descriptor is the texture descriptor of 03 section 3.8.6 (one level, identity swizzle, a generic
  /// linear plane), in the storage array that is table 2.
  /// A copy of the storage images' descriptors as they stand, up to the highest written (at least one entry).
  func snapshotStorage(held: inout [Region]) throws(GPUError) -> (region: Region, bytes: Int) {
    let words = storageWords.isEmpty ? [UInt32](repeating: 0, count: Heap.entryWords) : storageWords
    if let c = storageCopy, c.generation == storageGeneration { return (c.region, words.count * 4) }
    let region = try makeRegion(words.count * 4)
    store(words, in: region, at: 0)
    if let old = storageCopy { held.append(old.region) }
    storageCopy = (region, storageGeneration)
    return (region, words.count * 4)
  }

  // MARK: Pipelines

  public func makeGraphicsPipeline(_ d: GraphicsPipelineDescriptor) throws(GPUError) -> GPUPipeline {
    if let e = d.check(limits: baseLimits) { throw e }
    // The pass's blend descriptors, targets and fragment outputs are written for one colour target at least: a pipeline that draws
    // into depth or stencil alone is made for the target its passes have beside it (`scratchTarget`), which it writes no component of.
    var d = d
    if d.colorFormats.isEmpty {
      d.colorFormats = [.rgba8]
      d.attachmentBlends = [ColorBlendAttachment(writeMask: ColorMask(rawValue: 0))]
      d.logicOp = nil
    }
    for c in d.colorFormats where c == .r8 { throw .unsupported("a pipeline that draws into \(c)") }
    _ = try PipelineMapping.mode(d.topology)
    // The blend of each colour attachment (09 section 9.7.1): fixed function where the blender can do it, a blend shader where it
    // can't. A draw decides again with the constants it has (appendDraw); here only whether the fragment shader may have to call one.
    let srgb = d.colorFormats[0] == .bgra8srgb
    var state = GraphicsState(
      topology: d.topology, restart: d.primitiveRestart, raster: d.rasterization, depthStencil: d.depthStencil,
      depthStencilFormat: d.depthStencilFormat, blend: d.effectiveBlends[0], formats: d.colorFormats, blends: d.effectiveBlends,
      constants: d.blendConstants, dynamic: d.dynamic, srgb: srgb, logicOp: d.logicOp.map { PipelineMapping.logic($0) },
      fragmentCalls: false, multisample: d.multisample)
    state.viewportCount = Int(d.viewportCount)
    state.fragmentCalls = PipelineMapping.mayNeedBlendShader(state)
    let blend = PipelineMapping.blendTargets(state, constants: d.blendConstants)[0].descriptor
    let fragment = try compile(d.fragment, blendShaders: state.fragmentCalls)
    guard let fs = fragment.fragment else { throw .invalid("the fragment module has no fragment shader") }
    // A multiview pipeline's vertex shader stores its outputs for each view of the mask (valhall 07 section 7.8.2).
    let vertex = try compile(d.vertex, nonPerspective: fs.nonPerspectiveMask, viewMask: d.viewMask)
    guard let vs = vertex.vertex else { throw .invalid("the vertex module has no vertex shader") }
    return GPUPipeline(handle: pipelines.insert(.graphics(vertex: vs, fragment: fs, format: d.colorFormats[0], blend: blend, state: state)), kind: .graphics)
  }

  public func makeComputePipeline(spirv: [UInt8]) throws(GPUError) -> GPUPipeline {
    let words = try spirvWords(spirv)
    let compiled: CompiledShader
    do { compiled = try ValhallBackend.compile(spirv: words, options: BackendOptions(arch: transport.info.arch)) } catch {
      throw .unsupported("the compiler refused the shader: " + describe(error))
    }
    guard compiled.layout.bindings.isEmpty else {
      throw .unsupported("a compute shader with descriptor buffers: the core's layout is the heap and a root pointer")
    }
    return GPUPipeline(handle: pipelines.insert(.compute(compiled.shader, compiled.layout)), kind: .compute)
  }

  public func destroy(_ pipeline: GPUPipeline) { _ = pipelines.remove(pipeline.handle) }

  func spirvWords(_ bytes: [UInt8]) throws(GPUError) -> [UInt32] {
    guard bytes.count % 4 == 0, bytes.count >= 20 else { throw .invalid("not SPIR-V (\(bytes.count) bytes)") }
    var words: [UInt32] = []
    words.reserveCapacity(bytes.count / 4)
    var i = 0
    while i < bytes.count {
      words.append(UInt32(bytes[i]) | UInt32(bytes[i + 1]) << 8 | UInt32(bytes[i + 2]) << 16 | UInt32(bytes[i + 3]) << 24)
      i += 4
    }
    guard words[0] == 0x0723_0203 else { throw .invalid("not SPIR-V (the magic is 0x\(String(words[0], radix: 16)))") }
    return words
  }

  func compile(_ bytes: [UInt8], nonPerspective: UInt32? = 0, blendShaders: Bool = false, viewMask: UInt32 = 0) throws(GPUError)
    -> CompiledGraphicsShader
  {
    let words = try spirvWords(bytes)
    var options = BackendOptions(arch: transport.info.arch, nonPerspectiveMask: nonPerspective)
    options.blendShaders = blendShaders
    options.viewMask = viewMask
    do {
      return try ValhallBackend.compileGraphics(spirv: words, options: options)
    } catch {
      throw .unsupported("the compiler refused the shader: " + describe(error))
    }
  }

  /// The blend shader for `spec` (09 sections 9.9 and 9.10), made once.
  func blendShader(_ spec: BlendShaderSpec) throws(GPUError) -> BlendShader {
    for b in blendShaders where b.spec == spec { return b.shader }
    let made: BlendShader
    do { made = try ValhallBackend.compileBlendShader(spec, options: BackendOptions(arch: transport.info.arch)) } catch {
      throw .unsupported("the compiler refused a blend shader: " + describe(error))
    }
    blendShaders.append((spec, made))
    return made
  }

  func describe(_ e: BackendError) -> String {
    switch e {
    case .unsupported(let s): return "unsupported: " + s
    case .invalidIR(let s): return "invalid IR: " + s
    case .outOfRegisters: return "out of registers"
    case .fauOverflow: return "the FAU block overflows"
    case .stackOverflow: return "the stack overflows"
    case .invalidOutput(let s): return "invalid output: " + s
    case .frontEnd(let s): return "front end: " + s
    }
  }

  // MARK: Queries

  public func makeQuerySet(_ kind: QueryKind, count: Int) throws(GPUError) -> GPUQuerySet {
    switch kind {
    case .timestamp:
      calibrate()
      guard baseLimits.features.timestampQueries else { throw .unsupported("timestamp queries: the GPU's counter can't be read") }
    case .occlusion: guard baseLimits.features.occlusionQueries else { throw .unsupported("occlusion queries") }
    case .pipelineStatistics: throw .unsupported("pipeline statistics queries: the GPU's counters are not driven")
    }
    guard count > 0, count <= 1 << 16 else { throw .invalid("a query set of \(count) queries") }
    reclaim()
    // One 64-bit word a query, in memory the CPU maps write-combining and the GPU writes (the counters live in the GPU's
    // cache until a clean, which every stream's tail does).
    // Occlusion counts accumulate in the GPU's caches (06 section 6.11.1), so their memory is mapped cacheable for the GPU.
    let region = try makeRegion(count * 8, gpuCacheable: kind == .occlusion && probeQueryCacheable)
    var i = 0
    while i < count {
      region.buffer.store(UInt64(0), at: i * 8)
      i += 1
    }
    return GPUQuerySet(handle: queries.insert(QueryRecord(region: region, kind: kind, count: count)), kind: kind, count: count)
  }

  public func destroy(_ set: GPUQuerySet) {
    guard let q = queries.remove(set.handle) else { return }
    retire([q.region])
  }

  public func results(_ set: GPUQuerySet, first: Int, count: Int) throws(GPUError) -> [UInt64] {
    guard let q = queries[set.handle] else { throw .invalid("a query set that isn't this device's") }
    guard first >= 0, count >= 0, first + count <= q.count else { throw .invalid("results past the query set") }
    var out: [UInt64] = []
    out.reserveCapacity(count)
    for i in first..<(first + count) { out.append(unsafe q.region.buffer.pointer.load(fromByteOffset: i * 8, as: UInt64.self)) }
    return out
  }

  /// The period of the GPU's timestamp counter in picoseconds as `calibrateTimestamps` measures it, and the CPU counter's
  /// frequency the device uses when it reads one (0: the measured period is what the device uses). For a test that the two
  /// agree.
  public func measuredTimestampPeriodPicoseconds() -> UInt64? { calibrateTimestamps() }
  public var counterFrequencyHertz: UInt64 { transport.counterFrequency() }
  /// The CPU's counter now, which the GPU's timestamps count in (0 where it can't be read): to place them on the CPU's clock.
  public var counterTicks: UInt64 { transport.counterTicks() }

  /// The period of the GPU's timestamp counter, in picoseconds, measured against the system clock: two timestamps 40 ms
  /// apart. The counter runs at the system timer's frequency (panthor 03 section 3.10), which the driver doesn't report
  /// to its clients, so the frequency is the measured one rounded to a MHz. Nil when it can't be measured.
  func calibrateTimestamps() -> UInt64? {
    guard let scratch = try? makeRegion(4096) else { return nil }
    var held: [Region] = []
    defer {
      retire([scratch] + held)
    }
    func sample() -> (ns: UInt64, ticks: UInt64)? {
      scratch.buffer.store(UInt64(0), at: 0)
      let before = transport.nanoseconds()
      do { try runTimestamps([scratch.address], held: &held) } catch { return nil }
      let after = transport.nanoseconds()
      return ((before + after) / 2, unsafe scratch.buffer.pointer.load(fromByteOffset: 0, as: UInt64.self))
    }
    // The first stream makes the compute group, which takes a while that the bracket of a sample must not include.
    guard sample() != nil, let a = sample() else { return nil }
    transport.pause(nanoseconds: 40_000_000)
    guard let b = sample(), b.ticks > a.ticks, b.ns > a.ns else { return nil }
    let hertz = (b.ticks - a.ticks) * 1_000_000_000 / (b.ns - a.ns)
    let rounded = (hertz + 500_000) / 1_000_000 * 1_000_000
    guard rounded > 0 else { return nil }
    return 1_000_000_000_000 / rounded
  }

  // MARK: The timeline

  /// The driver's timeline, or further where `wait` saw the chain ahead of it. Readback memory written by submissions
  /// up to it is maintained before it is returned, so a fence that is only polled reads what the GPU wrote.
  public var completed: UInt64 {
    let value = max(transport.readSync(timeline), reached)
    syncCached(upTo: value)
    return value
  }

  /// The timeline's sync is a kernel counter of the client's that the driver raises to each signalled value: a new handle to
  /// it that reads and waits.
  public func timelineHandle() -> UInt64? { transport.syncHandle(timeline) }

  public func wait(_ value: UInt64) throws(GPUError) {
    guard value > 0 else { return }
    if isLost { throw .lost }
    // A value no submission has signalled would never come.
    guard value <= rule.lastSignalled else { throw .invalid("a wait for \(value), which nothing submitted signals") }
    // Everything submitted is done once every step has added its one to the chain, after its last tail's clean: the CPU sees it in
    // memory before the driver's interrupt raises the timeline. A frame loop's wait (GL's glFinish) watches the word for a while
    // first; the timeline's own wait is for a longer one, a fault, or another value.
    if spinsForCompletion, value == rule.lastSignalled, let c = chainRegion, chainValue > 0 {
      let start = transport.nanoseconds()
      while chainWord(c) < chainValue {
        if transport.nanoseconds() &- start > Self.spinNanoseconds { break }
      }
      if chainWord(c) >= chainValue {
        _ = stepsRan(upTo: value)
        reached = value
        syncCached(upTo: value)
        reclaim()
        return
      }
    }
    guard transport.wait(sync: timeline, value: value, timeoutNanoseconds: 60_000_000_000) else {
      if let g = renderGroup, transport.groupState(g) != 0 {
        lose()
        throw .lost
      }
      throw .failed("a wait of the timeline for \(value)", code: 0)
    }
    // The driver raises the timeline when a submission's jobs are over, well or not: once it has, the submission's steps
    // have added theirs to the chain, unless a fault ended the group.
    if !stepsRan(upTo: value), let g = renderGroup, transport.groupState(g) != 0 {
      lose()
      throw .lost
    }
    syncCached(upTo: completed)
    reclaim()
  }

  /// `wait` for at most `timeoutNanoseconds`: false where the timeline did not reach `value` in that time.
  public func wait(_ value: UInt64, timeoutNanoseconds: UInt64) throws(GPUError) -> Bool {
    guard value > 0 else { return true }
    if isLost { throw .lost }
    guard value <= rule.lastSignalled else { throw .invalid("a wait for \(value), which nothing submitted signals") }
    guard transport.wait(sync: timeline, value: value, timeoutNanoseconds: timeoutNanoseconds) else {
      if let g = renderGroup, transport.groupState(g) != 0 {
        lose()
        throw .lost
      }
      return false
    }
    if !stepsRan(upTo: value), let g = renderGroup, transport.groupState(g) != 0 {
      lose()
      throw .lost
    }
    syncCached(upTo: completed)
    reclaim()
    return true
  }

  /// Whether the chain shows that the steps of the submissions up to the one that reaches `value` have run.
  func stepsRan(upTo value: UInt64) -> Bool {
    guard let c = chainRegion else { return true }
    let word = chainWord(c)
    while let e = chainEnds.first, e.chain <= word {
      stepsRanTo = e.signal
      chainEnds.removeFirst()
    }
    if value <= stepsRanTo { return true }
    guard let e = chainEnds.first(where: { $0.signal >= value }) ?? chainEnds.last else { return true }
    return word >= e.chain
  }

  /// The context is of no more use: a fault or a reset ended the group, or the driver says so, and the driver makes
  /// no group for it again. Every later submit and wait throws `.lost`; the caller makes a new device.
  func lose() {
    if isLost { return }
    isLost = true
    if let g = renderGroup {
      transport.destroyGroup(g)
      renderGroup = nil
    }
  }

  /// The chain's sync object as the GPU last left it in memory.
  func chainWord(_ c: Region) -> UInt64 { unsafe c.buffer.pointer.load(as: UInt64.self) }
}
