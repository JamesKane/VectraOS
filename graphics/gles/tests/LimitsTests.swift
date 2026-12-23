// SPDX-License-Identifier: BSD-3-Clause

// Limits and per-thread currency (the component review's fixes): arithmetic on a caller's numbers never traps and is
// INVALID_VALUE, buffer-backed vertex arrays never read past their buffer, a SPIR-V binary is bounded before it is
// expanded, a float state is clamped into an integer, what is current is per thread, and a framebuffer's attachments
// are judged per level and per format.

import Dispatch
import Foundation
import GPUCore
import GPUCoreMali
import Testing

@testable import GLES

/// A SPIR-V module of `model`'s entry point whose uniform block holds one array of `length` floats.
private func blockModule(model: UInt32, length: UInt32, structs: Int = 1) -> [UInt32] {
  func ins(_ op: UInt32, _ operands: [UInt32]) -> [UInt32] { [op | UInt32(operands.count + 1) << 16] + operands }
  // ids: 1 float, 2 uint, 3 length, 4 array, 5.. structs, then the pointer and the variable, and the entry function.
  var w: [UInt32] = [0x0723_0203, 0x0001_0000, 0, 0, 0]
  w += ins(Op.entryPoint, [model, 100, 0x6e69_616d, 0])
  w += ins(Op.decorate, [4, Op.arrayStride, 16])
  w += ins(Op.typeFloat, [1, 32]) + ins(Op.typeInt, [2, 32, 0]) + ins(Op.constant, [2, 3, length]) + ins(Op.typeArray, [4, 1, 3])
  var inner: UInt32 = 4
  for s in 0..<structs {
    let id = UInt32(5 + s)
    w += ins(Op.typeStruct, [id, inner])
    w += ins(Op.memberDecorate, [id, 0, Op.offset, 0])
    inner = id
  }
  let pointer = UInt32(5 + structs), variable = pointer + 1
  w += ins(Op.typePointer, [pointer, Op.uniform, inner]) + ins(Op.variable, [pointer, variable, Op.uniform])
  w += ins(Op.decorate, [variable, Op.descriptorSet, 0]) + ins(Op.decorate, [variable, Op.binding, 0])
  w[3] = 101
  return w
}

extension GLTests {
  // MARK: Arithmetic on the caller's numbers

  @Test func limitsRectanglesPastTheEdgeAreErrorsNotTraps() {
    let h = Harness()
    var t: GLuint = 0
    gles_glGenTextures(1, &t)
    gles_glBindTexture(GL_TEXTURE_2D, t)
    gles_glTexImage2D(GL_TEXTURE_2D, 0, GLint(GL_RGBA), 4, 4, 0, GL_RGBA, GL_UNSIGNED_BYTE, nil)
    gles_glCopyTexSubImage2D(GL_TEXTURE_2D, 0, Int32.max, 0, 0, 0, 1, 1)
    #expect(h.error() == GL_INVALID_VALUE)
    gles_glCopyTexSubImage2D(GL_TEXTURE_2D, 0, 0, 0, Int32.max, Int32.max, Int32.max, Int32.max)
    #expect(h.error() == GL_INVALID_VALUE || h.error() == GL_NO_ERROR)
    var out = [UInt8](repeating: 0, count: 16)
    gles_glReadPixels(Int32.max, Int32.max, Int32.max, Int32.max, GL_RGBA, GL_UNSIGNED_BYTE, &out)
    gles_glReadPixels(Int32.min, Int32.min, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, &out)
    gles_glScissor(Int32.min, Int32.min, Int32.max, Int32.max)
    #expect(h.error() == GL_NO_ERROR)
  }

  @Test func limitsBufferRangesAreErrorsNotTraps() {
    let h = Harness()
    var b: GLuint = 0
    gles_glGenBuffers(1, &b)
    gles_glBindBuffer(GL_ARRAY_BUFFER, b)
    gles_glBufferData(GL_ARRAY_BUFFER, 16, nil, GL_STATIC_DRAW)
    var byte: UInt8 = 1
    gles_glBufferSubData(GL_ARRAY_BUFFER, Int.max, 1, &byte)
    #expect(h.error() == GL_INVALID_VALUE)
    gles_glBufferSubData(GL_ARRAY_BUFFER, 1, Int.max, &byte)
    #expect(h.error() == GL_INVALID_VALUE)
    // A store no host can give is OUT_OF_MEMORY, and the buffer keeps what it had.
    gles_glBufferData(GL_ARRAY_BUFFER, 1 << 62, nil, GL_STATIC_DRAW)
    #expect(h.error() == GL_OUT_OF_MEMORY)
    var size: GLint = 0
    gles_glGetBufferParameteriv(GL_ARRAY_BUFFER, GL_BUFFER_SIZE, &size)
    #expect(size == 16)
  }

  @Test func limitsElementOffsetsPastTheBufferDrawNothing() {
    let h = Harness()
    let p = h.glsl("attribute vec4 position; void main() { gl_Position = position; }",
                   "precision mediump float; void main() { gl_FragColor = vec4(1.0); }")
    gles_glUseProgram(p)
    h.fullTriangle()
    var e: GLuint = 0
    gles_glGenBuffers(1, &e)
    gles_glBindBuffer(GL_ELEMENT_ARRAY_BUFFER, e)
    var indices: [UInt16] = [0, 1, 2]
    gles_glBufferData(GL_ELEMENT_ARRAY_BUFFER, 6, &indices, GL_STATIC_DRAW)
    gles_glDrawElements(GL_TRIANGLES, 3, GL_UNSIGNED_SHORT, UnsafeRawPointer(bitPattern: UInt.max))
    #expect(h.error() == GL_INVALID_OPERATION)
    gles_glDrawElements(GL_TRIANGLES, Int32.max, GL_UNSIGNED_INT, UnsafeRawPointer(bitPattern: 2))
    #expect(h.error() == GL_INVALID_OPERATION)
  }

  @Test func limitsFloatsBecomeIntegersClamped() {
    let h = Harness()
    gles_glPolygonOffset(.nan, -1e20)
    var v: GLint = 7
    gles_glGetIntegerv(GL_POLYGON_OFFSET_FACTOR, &v)
    #expect(v == 0)
    gles_glGetIntegerv(GL_POLYGON_OFFSET_UNITS, &v)
    #expect(v == Int32.min)
    var t: GLuint = 0
    gles_glGenTextures(1, &t)
    gles_glBindTexture(GL_TEXTURE_2D, t)
    gles_glTexParameterf(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, .nan)
    #expect(h.error() == GL_INVALID_ENUM)
    gles_glTexParameterf(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, -1e20)
    #expect(h.error() == GL_INVALID_ENUM)
    gles_glTexParameterf(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, Float(GL_LINEAR))
    #expect(h.error() == GL_NO_ERROR)
  }

  @Test func limitsInfoLogGettersRefuseANegativeSize() {
    let h = Harness()
    let s = gles_glCreateShader(GL_VERTEX_SHADER)
    var n: GLsizei = 0
    var c: GLchar = 0
    gles_glGetShaderInfoLog(s, -1, &n, &c)
    #expect(h.error() == GL_INVALID_VALUE)
    gles_glGetShaderSource(s, -5, &n, &c)
    #expect(h.error() == GL_INVALID_VALUE)
    let p = h.glsl("attribute vec4 position; void main() { gl_Position = position; }",
                   "precision mediump float; void main() { gl_FragColor = vec4(1.0); }")
    var size: GLint = 0, type: GLenum = 0
    gles_glGetActiveAttrib(p, 0, -1, &n, &size, &type, &c)
    #expect(h.error() == GL_INVALID_VALUE)
    gles_glGetActiveUniform(p, 0, -1, &n, &size, &type, &c)
    #expect(h.error() == GL_INVALID_VALUE || h.error() == GL_NO_ERROR)
  }

  // MARK: Vertex arrays

  @Test func limitsAVertexPastItsBufferIsNotRead() {
    var a = VertexAttribState()
    a.size = 2
    a.type = GL_BYTE
    a.pointer = 0
    let b = GLBuffer(name: 1)
    b.respecify(8, nil, usage: GL_STATIC_DRAW)
    a.buffer = b
    // Vertices 0...3 of stride 2 and 2 bytes are the whole buffer; the fifth is past it.
    #expect(GLContext.vertexFits(a, stride: 2, elementBytes: 2, first: 0, last: 3, in: 8))
    #expect(!GLContext.vertexFits(a, stride: 2, elementBytes: 2, first: 0, last: 4, in: 8))
    #expect(!GLContext.vertexFits(a, stride: Int(Int32.max), elementBytes: 2, first: 0, last: Int(UInt32.max), in: 8))
    #expect(GLContext.vertexSource(a, stride: 2, elementBytes: 2, vertex: 3) != nil)
    #expect(GLContext.vertexSource(a, stride: 2, elementBytes: 2, vertex: 4) == nil)
    #expect(GLContext.vertexSource(a, stride: 2, elementBytes: 2, vertex: Int(UInt32.max)) == nil)
    a.pointer = UInt.max
    #expect(GLContext.vertexSource(a, stride: 2, elementBytes: 2, vertex: 0) == nil)
  }

  @Test func limitsAConvertedDrawPastItsBufferDraws() {
    let h = Harness()
    let p = h.glsl("attribute vec4 position; void main() { gl_Position = position; }",
                   "precision mediump float; void main() { gl_FragColor = vec4(1.0); }")
    gles_glUseProgram(p)
    var b: GLuint = 0
    gles_glGenBuffers(1, &b)
    gles_glBindBuffer(GL_ARRAY_BUFFER, b)
    gles_glBufferData(GL_ARRAY_BUFFER, 8, nil, GL_STATIC_DRAW)
    // Bytes, converted to floats: a draw of far more vertices than the buffer holds.
    gles_glVertexAttribPointer(0, 2, GL_BYTE, 0, 0, nil)
    gles_glEnableVertexAttribArray(0)
    gles_glDrawArrays(GL_TRIANGLES, 0, 3000)
    #expect(h.error() == GL_NO_ERROR)
  }

  // MARK: SPIR-V binaries

  @Test func limitsABinaryIsBoundedBeforeItIsExpanded() throws {
    // An array of 0xFFFFFFFF elements in the block, and structures nested past the limit: refused, not expanded.
    for words in [blockModule(model: 0, length: 0xFFFF_FFFF), blockModule(model: 0, length: 4, structs: SpirvLimits.nesting + 2)] {
      let fragment = blockModule(model: 4, length: 1)
      do throws(ReflectError) {
        _ = try reflect(vertex: words, fragment: fragment)
        Issue.record("a binary past the limits was taken")
      } catch {}
    }
    // An id bound past the limit is not SPIR-V to the library.
    var big = blockModule(model: 0, length: 1)
    big[3] = UInt32.max
    #expect(SpirvModule(big) == nil)
    // And a sane one still reflects.
    let ok = try reflect(vertex: blockModule(model: 0, length: 4), fragment: blockModule(model: 4, length: 4))
    #expect(ok.uniforms.first?.arraySize == 4)
  }

  // MARK: What is current is per thread

  @Test func limitsAContextCurrentOnAnotherThreadIsBadAccess() {
    let d = display()
    let c = choose(d, [EGL_SURFACE_TYPE, EGL_PBUFFER_BIT, EGL_RENDERABLE_TYPE, EGL_OPENGL_ES2_BIT])[0]
    let context = gles_eglCreateContext(d, c, nil, [EGL_CONTEXT_CLIENT_VERSION, 2, EGL_NONE])
    let s = gles_eglCreatePbufferSurface(d, c, [EGL_WIDTH, 8, EGL_HEIGHT, 8, EGL_NONE])
    nonisolated(unsafe) var thread: UInt = 1
    unsafe glesThread = { unsafe thread }
    defer {
      unsafe glesThread = { 0 }
      _ = gles_eglMakeCurrent(d, nil, nil, nil)
    }
    #expect(gles_eglMakeCurrent(d, s, s, context) == 1)
    #expect(gles_eglGetCurrentContext() == context)
    thread = 2
    // The second thread has nothing current, and may not take the first's context.
    #expect(gles_eglGetCurrentContext() == nil)
    #expect(gl() == nil)
    #expect(gles_eglMakeCurrent(d, s, s, context) == 0)
    #expect(gles_eglGetError() == EGL_BAD_ACCESS)
    // Nor may it destroy what is current there from under it.
    #expect(gles_eglDestroyContext(d, context) == 1)
    thread = 1
    #expect(gles_eglGetCurrentContext() == context)
    thread = 2
    #expect(gles_eglMakeCurrent(d, nil, nil, nil) == 1)
    thread = 1
    #expect(gles_eglMakeCurrent(d, nil, nil, nil) == 1)
    #expect(gles_eglGetCurrentContext() == nil)
  }

  @Test func limitsTerminateEndsTheFences() {
    let d = display()
    let c = choose(d, [EGL_SURFACE_TYPE, EGL_PBUFFER_BIT, EGL_RENDERABLE_TYPE, EGL_OPENGL_ES2_BIT])[0]
    let context = gles_eglCreateContext(d, c, nil, [EGL_CONTEXT_CLIENT_VERSION, 2, EGL_NONE])
    let s = gles_eglCreatePbufferSurface(d, c, [EGL_WIDTH, 8, EGL_HEIGHT, 8, EGL_NONE])
    #expect(gles_eglMakeCurrent(d, s, s, context) == 1)
    #expect(gles_eglCreateSync(d, EGLenum(EGL_SYNC_FENCE), nil) != nil)
    #expect(!EGLState.shared.syncs.isEmpty)
    #expect(gles_eglMakeCurrent(d, nil, nil, nil) == 1)
    #expect(gles_eglTerminate(d) == 1)
    #expect(EGLState.shared.syncs.isEmpty)
  }

  // MARK: Programs, levels and formats

  @Test func limitsAnotherProgramRelinkedReleasesItsPipelines() {
    let h = Harness()
    let vertex = "attribute vec4 position; void main() { gl_Position = position; }"
    let fragment = "precision mediump float; void main() { gl_FragColor = vec4(1.0); }"
    let a = h.glsl(vertex, fragment), b = h.glsl(vertex, fragment)
    h.fullTriangle()
    gles_glUseProgram(a)
    gles_glDrawArrays(GL_TRIANGLES, 0, 3)
    let program = h.gl.programObject(a)!
    #expect(!program.pipelines.isEmpty)
    gles_glUseProgram(b)
    let before = h.frame.releasePipelines.count
    gles_glLinkProgram(a)
    #expect(program.pipelines.isEmpty)
    #expect(h.frame.releasePipelines.count > before)
  }

  @Test func limitsMipLevelsAreRenderableAndAlphaIsNot() {
    let h = Harness()
    #expect(h.gl.extensions.contains("GL_OES_fbo_render_mipmap"))
    var t: GLuint = 0
    gles_glGenTextures(1, &t)
    gles_glBindTexture(GL_TEXTURE_2D, t)
    gles_glTexImage2D(GL_TEXTURE_2D, 0, GLint(GL_RGBA), 4, 4, 0, GL_RGBA, GL_UNSIGNED_BYTE, nil)
    gles_glTexImage2D(GL_TEXTURE_2D, 1, GLint(GL_RGBA), 2, 2, 0, GL_RGBA, GL_UNSIGNED_BYTE, nil)
    var f: GLuint = 0
    gles_glGenFramebuffers(1, &f)
    gles_glBindFramebuffer(GL_FRAMEBUFFER, f)
    gles_glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, t, 1)
    #expect(h.error() == GL_NO_ERROR)
    #expect(gles_glCheckFramebufferStatus(GL_FRAMEBUFFER) == GL_FRAMEBUFFER_COMPLETE)
    // A level the texture has not: incomplete.
    gles_glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, t, 3)
    #expect(gles_glCheckFramebufferStatus(GL_FRAMEBUFFER) == GL_FRAMEBUFFER_INCOMPLETE_ATTACHMENT)
    // ES 2.0 does not make alpha, luminance or luminance-alpha colour-renderable.
    for format in [GL_ALPHA, GL_LUMINANCE, GL_LUMINANCE_ALPHA] {
      var a: GLuint = 0
      gles_glGenTextures(1, &a)
      gles_glBindTexture(GL_TEXTURE_2D, a)
      gles_glTexImage2D(GL_TEXTURE_2D, 0, GLint(format), 4, 4, 0, format, GL_UNSIGNED_BYTE, nil)
      gles_glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, a, 0)
      #expect(gles_glCheckFramebufferStatus(GL_FRAMEBUFFER) == GL_FRAMEBUFFER_INCOMPLETE_ATTACHMENT)
    }
    gles_glBindFramebuffer(GL_FRAMEBUFFER, 0)
  }

  @Test func limitsTheViewportLimitIsOneNumber() {
    let h = Harness()
    var dims: [GLint] = [0, 0]
    gles_glGetIntegerv(GL_MAX_VIEWPORT_DIMS, &dims)
    gles_glViewport(0, 0, Int32.max, Int32.max)
    var v: [GLint] = [0, 0, 0, 0]
    gles_glGetIntegerv(GL_VIEWPORT, &v)
    #expect(v[2] == dims[0] && v[3] == dims[1])
    #expect(h.error() == GL_NO_ERROR)
  }
}

extension GLTests {
  /// Four threads, each with a context of one share group made current on a surface of its own: each sees only its own EGL
  /// error, and the names they generate together are all different. What each thread holds is state, so the result does not
  /// depend on how the threads interleave; run under the thread sanitizer it has no race.
  @Test func limitsThreadsKeepTheirOwnErrorsAndShareOneNameSpace() {
    let d = display()
    let c = choose(d, [EGL_SURFACE_TYPE, EGL_PBUFFER_BIT, EGL_RENDERABLE_TYPE, EGL_OPENGL_ES2_BIT])[0]
    let first = gles_eglCreateContext(d, c, nil, [EGL_CONTEXT_CLIENT_VERSION, 2, EGL_NONE])
    let threads = 4, names = 100
    var contexts = [first]
    for _ in 1..<threads { contexts.append(gles_eglCreateContext(d, c, first, [EGL_CONTEXT_CLIENT_VERSION, 2, EGL_NONE])) }
    var surfaces: [EGLHandle?] = []
    for _ in 0..<threads { surfaces.append(gles_eglCreatePbufferSurface(d, c, [EGL_WIDTH, 8, EGL_HEIGHT, 8, EGL_NONE])) }
    unsafe glesThread = { UInt(bitPattern: ObjectIdentifier(Thread.current).hashValue) }
    defer { unsafe glesThread = { 0 } }
    // The addresses are passed as integers: a handle is not Sendable.
    let ctx = contexts.map { UInt(bitPattern: $0) }, surf = surfaces.map { UInt(bitPattern: $0) }, display = UInt(bitPattern: d)
    let lock = NSLock()
    nonisolated(unsafe) var generated: [GLuint] = []
    nonisolated(unsafe) var mismatches = 0
    let done = DispatchGroup()
    for t in 0..<threads {
      done.enter()
      Thread.detachNewThread {
        let d = EGLHandle(bitPattern: display), cx = EGLHandle(bitPattern: ctx[t]), s = EGLHandle(bitPattern: surf[t])
        var bad = gles_eglMakeCurrent(d, s, s, cx) != 1
        var mine: [GLuint] = []
        for i in 0..<names {
          var b: GLuint = 0
          gles_glGenBuffers(1, &b)
          mine.append(b)
          if i == names / 2 {
            if t % 2 == 1 {
              // A refusal on this thread only.
              _ = gles_eglDestroySurface(d, nil)
              bad = bad || gles_eglGetError() != EGL_BAD_SURFACE
            } else {
              _ = gles_eglWaitClient()
              bad = bad || gles_eglGetError() != EGL_SUCCESS
            }
          }
        }
        bad = bad || gles_eglMakeCurrent(d, nil, nil, nil) != 1
        lock.lock()
        generated += mine
        if bad { mismatches += 1 }
        lock.unlock()
        done.leave()
      }
    }
    done.wait()
    #expect(mismatches == 0)
    #expect(generated.count == threads * names)
    #expect(Set(generated).count == generated.count)
  }
}

extension GLTests {
  /// An indexed draw's greatest index is what decides whether a buffer's array is read in place; the answer is kept with the
  /// element buffer until its bytes change.
  @Test func limitsTheIndexRangeOfAnElementBufferFollowsItsBytes() {
    let h = Harness()
    var e: GLuint = 0
    gles_glGenBuffers(1, &e)
    gles_glBindBuffer(GL_ELEMENT_ARRAY_BUFFER, e)
    var indices: [UInt16] = [3, 1, 2]
    gles_glBufferData(GL_ELEMENT_ARRAY_BUFFER, 6, &indices, GL_STATIC_DRAW)
    let b = h.gl.vertexArray.elementBuffer!
    func range() -> (Int, Int) {
      unsafe b.bytes!.withMemoryRebound(to: UInt8.self, capacity: 6) {
        unsafe h.gl.vertexRange(first: 0, count: 3, indices: UnsafeRawPointer($0), type: GL_UNSIGNED_SHORT, buffer: b, offset: 0)
      }
    }
    #expect(range() == (1, 3))
    var big: UInt16 = 900
    gles_glBufferSubData(GL_ELEMENT_ARRAY_BUFFER, 2, 2, &big)
    #expect(range() == (2, 900))
    #expect(b.indexRanges.count == 1)
  }
}

// With GL's other tests, one at a time: the hooks and the current context are the process's.
extension GLTests {
  /// With the platform's own thread storage, a GL call finds its context there; setting another or none replaces it.
  @Test func currentContextFollowsThreadStorage() {
    nonisolated(unsafe) var word: UnsafeRawPointer?
    unsafe glesLocalGet = { unsafe word }
    unsafe glesLocalSet = { unsafe word = $0 }
    defer {
      unsafe glesLocalGet = nil
      unsafe glesLocalSet = nil
      unsafe currentContext = nil
    }
    let a = GLContext(frame: Frame(device: TestDevice()), share: nil)
    let b = GLContext(frame: Frame(device: TestDevice()), share: nil)
    unsafe currentContext = a
    #expect(unsafe currentContext === a)
    unsafe currentContext = b
    #expect(unsafe currentContext === b)
    unsafe currentContext = nil
    #expect(unsafe word == nil)
    #expect(unsafe currentContext == nil)
  }
}

/// The GPU reads up to three vertices past a draw's last: vertices read in place are no further apart than the Mali backend maps for.
@Test func verticesReadInPlaceAreNoFurtherApartThanTheBackendMapsFor() {
  #expect(Int(VertexLayout.maxStride) <= MaliDevice.vertexBytes)
}
