// SPDX-License-Identifier: BSD-3-Clause

// A frame drawn while the theme changes is in the theme before, and isn't kept: kept, it stayed until the window's title
// or focus changed.

import Radharc
import Testing

@Test func whatWasDrawnAcrossAChangeOfThemeIsNotWanted() {
  var jobs = DrawJobs<String>()
  jobs.ask("one")
  jobs.ask("two")
  let first = jobs.next()
  #expect(first?.job == "one")
  #expect(jobs.wants(first!.generation))
  jobs.themeChanged()  // drawn, not yet handed over
  #expect(!jobs.wants(first!.generation))
  // What waited was asked for the theme before: the windows ask again.
  #expect(jobs.isEmpty)
  jobs.ask("one")
  let again = jobs.next()
  #expect(again.map { jobs.wants($0.generation) } == true && jobs.next() == nil)
}
