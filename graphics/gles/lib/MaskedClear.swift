// SPDX-License-Identifier: BSD-3-Clause

// glClear's colour where glColorMask keeps some channels (gles(2), "Clears"). The core's attachment clear writes every
// channel, so a clear under a partial mask is a draw: a strip of two triangles over the target, in a program of the
// library's own, with the user's colour mask and scissor in force and every other state that could touch the result
// (blend, depth, stencil, culling, coverage) off, then put back.

import GPUCore

/// The program the masked clear draws: one vec4 uniform, `c`, the clear colour.
private let maskedClearVertex = "attribute vec2 a; void main() { gl_Position = vec4(a, 0.0, 1.0); }"
private let maskedClearFragment = "precision mediump float; uniform vec4 c; void main() { gl_FragColor = c; }"

extension GLContext {
  /// The library's clear program, made at first use; nil where there is no GLSL front end or it did not link.
  func maskedClearProgram() -> GLProgram? {
    if let p = maskedClear { return p.linkStatus ? p : nil }
    guard let frontEnd = unsafe shaderFrontEnd else { return nil }
    let vs = GLShader(name: 0, type: GL_VERTEX_SHADER), fs = GLShader(name: 0, type: GL_FRAGMENT_SHADER)
    for (s, text) in [(vs, maskedClearVertex), (fs, maskedClearFragment)] {
      let (compiled, _) = frontEnd.compile(source: Array(text.utf8), fragment: s.isFragment)
      s.compiled = compiled
      s.compileStatus = compiled != nil
    }
    let p = GLProgram(name: 0)
    p.vertexShader = vs
    p.fragmentShader = fs
    p.bindings = [("a", 0)]
    p.link()
    maskedClear = p
    return p.linkStatus ? p : nil
  }

  /// Clears `color` (clamped, alpha already 1 where the target has none) into `t` through the colour mask and the scissor.
  /// False where it could not be drawn.
  func clearMasked(_ color: (Float, Float, Float, Float), _ t: RenderTarget) -> Bool {
    guard let p = maskedClearProgram() else { return false }
    let saved = (program, vertexArray, blend, cullFace, depthTest, depthMask, stencilTest, polygonOffsetFill, sampleAlphaToCoverage,
                 sampleCoverage, viewport)
    let vao = GLVertexArray(name: 0)
    vao.attributes[0].enabled = true
    vao.attributes[0].size = 2
    vao.attributes[0].type = GL_FLOAT
    program = p
    vertexArray = vao
    blend = false
    cullFace = false
    depthTest = false
    depthMask = false
    stencilTest = false
    polygonOffsetFill = false
    sampleAlphaToCoverage = false
    sampleCoverage = false
    viewport = (0, 0, t.width, t.height)
    pipelineSerial &+= 1
    lastPipeline = nil
    defer {
      (program, vertexArray, blend, cullFace, depthTest, depthMask, stencilTest, polygonOffsetFill, sampleAlphaToCoverage,
       sampleCoverage, viewport) = saved
      pipelineSerial &+= 1
      lastPipeline = nil
    }
    let values = [color.0, color.1, color.2, color.3]
    values.withUnsafeBytes { unsafe uniform(p.uniformLocation("c"), count: 1, components: 4, integers: false, $0.baseAddress) }
    let quad: [Float] = [-1, -1, 1, -1, -1, 1, 1, 1]
    quad.withUnsafeBytes {
      vao.attributes[0].pointer = unsafe UInt(bitPattern: $0.baseAddress)
      draw(GL_TRIANGLE_STRIP, first: 0, count: 4, indices: .none)
    }
    return true
  }
}
