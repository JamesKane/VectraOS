// SPDX-License-Identifier: BSD-3-Clause

// The memory of a pass's pre-frame shaders (valhall 08 section 8.10): the three frame shaders' draw descriptors, and for the
// colour load and the depth/stencil load each its blend or depth/stencil descriptor, push words, resource table, program
// descriptor and code. A pass has one set for its own loads, and, where it can render incrementally (`IncrementalRender`), a
// second for the loads of what its partial passes stored: the framebuffer descriptors of the two differ only in the words that
// name the frame shaders (word 0's modes and words 6 and 7), which the tiler-OOM handler patches.

struct FrameShaderBlocks {
  var colour: FramePreload?
  var zs: FramePreload?
  var dcdAt = 0, blendAt = 0, fauAt = 0, tableAt = 0, spdAt = 0, codeAt = 0
  var zsStateAt = 0, zsFauAt = 0, zsTableAt = 0, zsSpdAt = 0, zsCodeAt = 0
  /// The first frame shader's draw descriptor (06 section 6.13; 08 section 8.10.3), its blocks, and the second's.
  var dcd = [UInt32](repeating: 0, count: 32)
  var fauWords: [UInt64] = []
  var tableBytes: [UInt8] = []
  var spdWords: [UInt32] = []
  var zsDcd = [UInt32](repeating: 0, count: 32)
  var zsFauWords: [UInt64] = []
  var zsTableBytes: [UInt8] = []
  var zsSpdWords: [UInt32] = []
  var zsState = ZSDescriptorState()

  init(colour: FramePreload?, zs: FramePreload?) {
    self.colour = colour
    self.zs = zs
  }

  var isEmpty: Bool { colour == nil && zs == nil }

  /// The mode words of a framebuffer descriptor that use this set: word 0's first and second pre-frame modes (1 always, 3 early
  /// ZS always on arch 10 to 12), and the set's draw descriptors (`dcdAt`, a place the caller turns into an address).
  var preFrame0Mode: UInt32 { colour != nil ? 1 : 0 }
  var preFrame1Mode: UInt32 { zs != nil ? 3 : 0 }

  /// Lays the set out with `place` (size, alignment).
  mutating func place(_ place: (Int, Int) -> Int) {
    if isEmpty { return }
    dcdAt = place(3 * 128, 64)
    if let p = colour {
      blendAt = place(BlendDescriptor.size * p.targets, 64)
      fauAt = place(8 * max(p.shader.layout.slots, 1), 8)
      tableAt = place(DescriptorHeap.tableEntries * ResourceTable.entrySize, ResourceTable.alignment)
      spdAt = place(ShaderProgramDescriptor.size, ShaderProgramDescriptor.alignment)
      codeAt = place(p.shader.code.count * 8, 128)
    }
    // The second pre-frame shader (08 section 8.10.3): its depth/stencil descriptor, push words, resource table, program and code.
    if let p = zs {
      zsStateAt = place(DepthStencilDescriptor.size, DepthStencilDescriptor.alignment)
      zsFauAt = place(8 * max(p.shader.layout.slots, 1), 8)
      zsTableAt = place(DescriptorHeap.tableEntries * ResourceTable.entrySize, ResourceTable.alignment)
      zsSpdAt = place(ShaderProgramDescriptor.size, ShaderProgramDescriptor.alignment)
      zsCodeAt = place(p.shader.code.count * 8, 128)
    }
  }

  /// The words of the descriptors, once the block's address is known: `va` turns a place into an address, `zsdAt` is the pass's
  /// disabled depth/stencil descriptor and `tsdAt` its thread storage descriptor.
  mutating func make(samples: Int, zsdAt: Int, tsdAt: Int, va: (Int) -> UInt64) throws(DescriptorError) {
    if let p = colour {
      // Colour only, forced early, forward pixel kill allowed both ways, and the shader's output counts as writing the
      // tile (clean fragment write, flags 0 `[9]`): the table of 8.10.3.
      var f0 = DrawFlags0.colourOnly
      f0.pixelKill = .forceEarly
      f0.zsUpdate = .forceEarly
      f0.multisample = samples > 1
      // 8.10.3: evaluate per sample when the shader uses the sample index.
      dcd[0] = f0.word | 1 << 9 | (samples > 1 && p.shader.perSampleShading ? 1 << 11 : 0)
      dcd[1] = DrawFlags1.word(renderTargetMask: (1 << UInt32(p.targets)) - 1)
      dcd[5] = DrawFlags2.word(writeMask: (1 << UInt32(p.targets)) - 1)
      let zsd = va(zsdAt)
      dcd[10] = UInt32(truncatingIfNeeded: zsd)
      dcd[11] = UInt32(truncatingIfNeeded: zsd >> 32)
      let blendRegister = try BlendDescriptor.register(address: va(blendAt), count: p.targets)
      dcd[12] = UInt32(truncatingIfNeeded: blendRegister)
      dcd[13] = UInt32(truncatingIfNeeded: blendRegister >> 32)
      let table = try ResourceTable.pointer(address: va(tableAt), entryCount: DescriptorHeap.tableEntries)
      dcd[24] = UInt32(truncatingIfNeeded: table)
      dcd[25] = UInt32(truncatingIfNeeded: table >> 32)
      let spd = va(spdAt)
      dcd[26] = UInt32(truncatingIfNeeded: spd)
      dcd[27] = UInt32(truncatingIfNeeded: spd >> 32)
      let tsdPointer = va(tsdAt)
      dcd[28] = UInt32(truncatingIfNeeded: tsdPointer)
      dcd[29] = UInt32(truncatingIfNeeded: tsdPointer >> 32)
      if p.shader.layout.slots > 0 {
        let fau = try FAUPointer.value(address: va(fauAt), words: p.shader.layout.slots)
        dcd[30] = UInt32(truncatingIfNeeded: fau)
        dcd[31] = UInt32(truncatingIfNeeded: fau >> 32)
      }
      let handles = p.images.map { (set: $0.set, binding: $0.binding, handle: $0.handle) }
      fauWords = p.shader.layout.block(push: p.push, images: handles, dummySampler: p.dummySampler)
      tableBytes = try DescriptorHeap.resourceTable(heapAddress: p.heapAddress, heapBytes: p.heapBytes)
      spdWords = ShaderProgramDescriptor(
        stage: .fragment, registerClass: p.shader.registerClass, preloadMask: p.shader.preloadMask, binary: va(codeAt),
        coverageBitmaskType: 1).words
    }
    if let p = zs {
      // 8.10.3: kill and update Force Late (the shader writes depth or stencil), no forward pixel kill of others, its own
      // fragments may be killed, a clean fragment write, no colour (no blend descriptors), every sample.
      var f0 = DrawFlags0.colourOnly
      f0.allowForwardPixelToKill = false
      f0.pixelKill = .forceLate
      f0.zsUpdate = .forceLate
      f0.multisample = samples > 1
      zsDcd[0] = f0.word | 1 << 9 | (samples > 1 && p.shader.perSampleShading ? 1 << 11 : 0)
      zsDcd[1] = DrawFlags1.word(renderTargetMask: 0)
      zsDcd[5] = DrawFlags2.word(writeMask: 0)
      // 8.10.3.2: depth Always, written from the shader when it writes depth; the stencil test Always, Replace, from the shader,
      // when it writes stencil; every mask 0xFF; depth cull off.
      zsState.depthFunction = 7
      zsState.depthClip = false
      if p.shader.writesDepth {
        zsState.depthWrite = true
        zsState.depthFromShader = true
      }
      if p.shader.writesStencil {
        var face = StencilFaceWords()
        face.function = 7
        face.failOperation = 1
        face.depthFailOperation = 1
        face.passOperation = 1
        zsState.stencilTest = true
        zsState.stencilFromShader = true
        zsState.front = face
        zsState.back = face
      }
      let zsd = va(zsStateAt)
      zsDcd[10] = UInt32(truncatingIfNeeded: zsd)
      zsDcd[11] = UInt32(truncatingIfNeeded: zsd >> 32)
      let table = try ResourceTable.pointer(address: va(zsTableAt), entryCount: DescriptorHeap.tableEntries)
      zsDcd[24] = UInt32(truncatingIfNeeded: table)
      zsDcd[25] = UInt32(truncatingIfNeeded: table >> 32)
      let spd = va(zsSpdAt)
      zsDcd[26] = UInt32(truncatingIfNeeded: spd)
      zsDcd[27] = UInt32(truncatingIfNeeded: spd >> 32)
      let tsdPointer = va(tsdAt)
      zsDcd[28] = UInt32(truncatingIfNeeded: tsdPointer)
      zsDcd[29] = UInt32(truncatingIfNeeded: tsdPointer >> 32)
      if p.shader.layout.slots > 0 {
        let fau = try FAUPointer.value(address: va(zsFauAt), words: p.shader.layout.slots)
        zsDcd[30] = UInt32(truncatingIfNeeded: fau)
        zsDcd[31] = UInt32(truncatingIfNeeded: fau >> 32)
      }
      let handles = p.images.map { (set: $0.set, binding: $0.binding, handle: $0.handle) }
      zsFauWords = p.shader.layout.block(push: p.push, images: handles, dummySampler: p.dummySampler)
      zsTableBytes = try DescriptorHeap.resourceTable(heapAddress: p.heapAddress, heapBytes: p.heapBytes)
      zsSpdWords = ShaderProgramDescriptor(
        stage: .fragment, registerClass: p.shader.registerClass, preloadMask: p.shader.preloadMask, binary: va(zsCodeAt),
        coverageBitmaskType: 1).words
    }
  }

  /// Stores the set's blocks in the pass's block.
  func store(into m: inout MemoryImage) {
    if let p = colour {
      m.store(words: dcd, at: dcdAt)
      for t in 0..<p.targets {
        m.store(words: BlendDescriptor(renderTarget: t, isSRGB: p.isSRGB, integer: p.integer, packed: p.packed).words, at: blendAt + t * BlendDescriptor.size)
      }
      for (i, w) in fauWords.enumerated() { m.store(w, at: fauAt + 8 * i) }
      m.store(bytes: tableBytes, at: tableAt)
      m.store(words: spdWords, at: spdAt)
      m.store(words: p.shader.code, at: codeAt)
    }
    if let p = zs {
      m.store(words: zsDcd, at: dcdAt + 128)
      m.store(words: zsState.words, at: zsStateAt)
      for (i, w) in zsFauWords.enumerated() { m.store(w, at: zsFauAt + 8 * i) }
      m.store(bytes: zsTableBytes, at: zsTableAt)
      m.store(words: zsSpdWords, at: zsSpdAt)
      m.store(words: p.shader.code, at: zsCodeAt)
    }
  }
}
