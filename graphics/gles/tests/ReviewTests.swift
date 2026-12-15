// SPDX-License-Identifier: BSD-3-Clause

// Review checks (component review, GLES): each fails today, on the mechanism it names. The three that trap
// (reviewTexSubImageOffsetOverflow, reviewTexParameterfHugeValue, reviewGetIntegerOfHugeFloat) end the process, so
// run each alone: `swift test --filter GLESTests.GLTests/<name>`.

import GPUCore
import Testing

@testable import GLES

extension GLTests {
  /// ES 2.0 table 4.1: SRC_ALPHA_SATURATE is a source factor only; as a destination it is INVALID_ENUM.
  /// Context.swift isBlendFactor ignores its `destination` argument.
  @Test func reviewBlendDestinationRefusesSaturate() {
    let h = Harness()
    gles_glBlendFunc(GL_ONE, GL_SRC_ALPHA_SATURATE)
    #expect(h.error() == GL_INVALID_ENUM)
  }

  /// glClear is masked by glColorMask. A clear of part of the surface goes to clearAttachments, which ignores it
  /// (Draw.swift clear: the `whole && colorWhole` arm is the only one that checks the mask).
  @Test func reviewClearHonoursColorMaskInsideScissor() {
    let h = Harness()
    gles_glClearColor(0, 0, 0, 0)
    gles_glClear(GL_COLOR_BUFFER_BIT)
    gles_glEnable(GL_SCISSOR_TEST)
    gles_glScissor(0, 0, 8, 8)
    gles_glColorMask(1, 0, 0, 1)
    gles_glClearColor(1, 1, 1, 1)
    gles_glClear(GL_COLOR_BUFFER_BIT)
    #expect(h.read(0, 0) == [255, 0, 0, 255])
  }

  /// A scissor box of x = 1, width = INT_MAX is valid and reaches the right edge; coreScissor sums them with
  /// `&+`, which wraps to a negative edge and an empty box (Draw.swift coreScissor).
  @Test func reviewScissorSumDoesNotWrap() {
    let h = Harness()
    gles_glEnable(GL_SCISSOR_TEST)
    gles_glScissor(1, 0, Int32.max, 10)
    let t = h.gl.currentTarget()!
    let area = h.gl.coreScissor(t)
    #expect(area.x == 1 && area.width == UInt32(t.width) - 1)
  }

  /// glTexSubImage2D(x: INT_MAX, width: 1): INVALID_VALUE, not an overflow trap (Textures.swift texSubImage2D, `x + width`).
  @Test func reviewTexSubImageOffsetOverflow() {
    let h = Harness()
    var t: GLuint = 0
    gles_glGenTextures(1, &t)
    gles_glBindTexture(GL_TEXTURE_2D, t)
    gles_glTexImage2D(GL_TEXTURE_2D, 0, GLint(GL_RGBA), 1, 1, 0, GL_RGBA, GL_UNSIGNED_BYTE, nil)
    var texel: [UInt8] = [1, 2, 3, 4]
    gles_glTexSubImage2D(GL_TEXTURE_2D, 0, Int32.max, 0, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, &texel)
    #expect(h.error() == GL_INVALID_VALUE)
  }

  /// glTexParameterf with a float no GLenum holds is INVALID_ENUM, not a trap (Textures.swift texParameter: `Int32(fvalue)`).
  @Test func reviewTexParameterfHugeValue() {
    let h = Harness()
    var t: GLuint = 0
    gles_glGenTextures(1, &t)
    gles_glBindTexture(GL_TEXTURE_2D, t)
    gles_glTexParameterf(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, 1e20)
    #expect(h.error() == GL_INVALID_ENUM)
  }

  /// glGetIntegerv of a float state far past Int32 clamps, it doesn't trap (Queries.swift asIntegers: `Int32(x.rounded())`).
  @Test func reviewGetIntegerOfHugeFloat() {
    let h = Harness()
    gles_glPolygonOffset(1e20, 0)
    var v: GLint = 0
    gles_glGetIntegerv(GL_POLYGON_OFFSET_FACTOR, &v)
    #expect(v == Int32.max)
    #expect(h.error() == GL_NO_ERROR)
  }

  /// A negative bufSize is INVALID_VALUE (Exports copyOut returns with length 0 and no error).
  @Test func reviewInfoLogNegativeBufferSize() {
    let h = Harness()
    let p = gles_glCreateProgram()
    var n: GLsizei = 7
    var c: GLchar = 0
    gles_glGetProgramInfoLog(p, -1, &n, &c)
    #expect(h.error() == GL_INVALID_VALUE)
  }

  /// Level 1 specified before level 0 is legal and keeps its data; texImage2D drops it (Textures.swift texImage2D:
  /// no base, no image, upload's `guard let image` returns), and level 0 later never uploads it.
  @Test func reviewMipLevelGivenBeforeTheBaseKeepsItsTexels() {
    let h = Harness()
    var t: GLuint = 0
    gles_glGenTextures(1, &t)
    gles_glBindTexture(GL_TEXTURE_2D, t)
    var small = [UInt8](repeating: 9, count: 2 * 2 * 4)
    gles_glTexImage2D(GL_TEXTURE_2D, 1, GLint(GL_RGBA), 2, 2, 0, GL_RGBA, GL_UNSIGNED_BYTE, &small)
    var big = [UInt8](repeating: 7, count: 4 * 4 * 4)
    gles_glTexImage2D(GL_TEXTURE_2D, 0, GLint(GL_RGBA), 4, 4, 0, GL_RGBA, GL_UNSIGNED_BYTE, &big)
    gles_glFinish()
    var level1Uploads = 0
    for case .copyBufferToImageRegions(_, _, let regions) in h.test.commands {
      level1Uploads += regions.filter { $0.subresource.mip == 1 }.count
    }
    #expect(level1Uploads == 1)
  }

  /// MakeCurrent of the same context on another surface leaves the first surface marked bound to it, so
  /// eglDestroySurface keeps it (EGL.swift makeCurrent clears `boundContext` only when the context changes).
  @Test func reviewSurfaceLeftByMakeCurrentIsDestroyed() {
    let d = display()
    let c = choose(d, [EGL_SURFACE_TYPE, EGL_PBUFFER_BIT, EGL_RENDERABLE_TYPE, EGL_OPENGL_ES2_BIT])[0]
    let context = gles_eglCreateContext(d, c, nil, [EGL_CONTEXT_CLIENT_VERSION, 2, EGL_NONE])
    let a = gles_eglCreatePbufferSurface(d, c, [EGL_WIDTH, 8, EGL_HEIGHT, 8, EGL_NONE])
    let b = gles_eglCreatePbufferSurface(d, c, [EGL_WIDTH, 8, EGL_HEIGHT, 8, EGL_NONE])
    #expect(gles_eglMakeCurrent(d, a, a, context) == 1)
    let image = egl.surface(a)!.image!.handle
    #expect(gles_eglMakeCurrent(d, b, b, context) == 1)
    #expect(gles_eglDestroySurface(d, a) == 1)
    let device = EGLState.shared.display.device as! TestDevice
    #expect(device.destroyedImages.contains(image))
    #expect(gles_eglMakeCurrent(d, nil, nil, nil) == 1)
  }
}
