// SPDX-License-Identifier: BSD-3-Clause

// Atomics on workgroup memory around workgroup barriers, in a workgroup of fewer invocations than a warp has lanes.

import ShaderCompiler
import ShaderTestKit
import Testing
import ValhallBackend
import ValhallBridge
import ValhallISA

@Suite struct BarrierAtomicTests {
  @Test func threeInvocationsAddToAWordTheFirstSetAfterABarrier() throws {
    let cs = try compileGLSL("barrieratomic.comp")
    let out = try run(cs, [pack([123, 123, 123, 123])])
    #expect(unpack(out[0])[0] == 10)
    // The other words are left as they were.
    #expect(unpack(out[0])[1] == 123)
  }
}
