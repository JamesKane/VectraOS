// SPDX-License-Identifier: BSD-3-Clause

// A client's image budget, the size accepted, and the renderers opened after
// one fails (radharc(4)).

import Testing

import Radharc

@Suite struct LimitsTests {
  @Test func aClientIsRefusedAtItsCountAndItsBytes() {
    #expect(ImageBudget.admits(count: 0, bytes: 0, adding: ImageBudget.maxBytes))
    #expect(!ImageBudget.admits(count: 0, bytes: 0, adding: ImageBudget.maxBytes + 1))
    #expect(ImageBudget.admits(count: ImageBudget.maxImages - 1, bytes: 0, adding: 4096))
    #expect(!ImageBudget.admits(count: ImageBudget.maxImages, bytes: 0, adding: 4096))
    #expect(!ImageBudget.admits(count: 1, bytes: ImageBudget.maxBytes - 4096, adding: 8192))
  }

  @Test func theSizeAcceptedIsTheRenderersAndTheCPUsWithoutOne() {
    #expect(ImageExtent.limit(renderer: 4096) == 4096)
    #expect(ImageExtent.limit(renderer: 16384) == ImageExtent.cpu)
    #expect(ImageExtent.limit(renderer: nil) == ImageExtent.cpu)
  }

  @Test func renderersAreOpenedAFewTimesThenTheCPUDraws() {
    var r = GPUReopen()
    let opened = (0..<GPUReopen.limit + 2).map { _ in r.failed() }
    #expect(opened == [true, true, true, false, false] && r.gaveUp)
  }

  @Test func onlyASteadyRendererStartsTheCountOver() {
    var r = GPUReopen()
    for _ in 0..<GPUReopen.limit {
      let open = r.failed()
      #expect(open)
      for _ in 0..<GPUReopen.steady - 1 { r.drew() }
    }
    r.drew()  // the last renderer's steady frame
    #expect(r.attempts == 0)
    let open = r.failed()
    #expect(open && !r.gaveUp)
  }
}
