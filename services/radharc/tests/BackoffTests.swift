// SPDX-License-Identifier: BSD-3-Clause

// The wait before a stream that ended is opened again: doubling to a limit, the first again once it gave something.

import Radharc
import Testing

@Test func aStreamThatEndedIsTriedAgainAfterLongerWaitsToALimit() {
  var b = Backoff(first: 100, limit: 500)
  #expect([b.next(), b.next(), b.next(), b.next(), b.next()] == [100, 200, 400, 500, 500])
  b.reset()
  #expect(b.next() == 100)
}
