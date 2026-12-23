// SPDX-License-Identifier: BSD-3-Clause

// The native suite's judging from a board's console (vx remote test).

import Hardware
import Testing

@Test func budgetLinesAreReadWhereverTheyStart() {
  #expect(Budget(line: "[00012.388] 03052:03058> m2: budget name=process.spawn_to_main value=14299374 unit=ns limit=200000")
    == Budget(name: "process.spawn_to_main", value: 14_299_374, unit: "ns", limit: 200_000))
  // A WARNING or ERROR record has a letter after its tid (D209).
  #expect(Budget(line: "[00012.388] 03052:03058 W> m2: budget name=x value=3 unit=ns limit=1")!.over)
  #expect(Budget(line: "  budget name=boot.loader value=168845310 unit=ns")!.limit == nil)
  #expect(Budget(line: "  budget name=boot.userboot_start value=221 unit=ns target=100")!.over == false)
  #expect(Budget(line: "m2: budget name=x value=3 unit=count limit=1")!.over)
  #expect(Budget(line: "m2: 9 budget(s) over (reported, not enforced: see vx bench)") == nil)
  #expect(Budget(line: "budget name=x unit=ns") == nil)
}

@Test func aRunPassesWhenTheMachineRestartsAndFailsOnAPanicOrACheck() {
  var run = NativeRun()
  #expect(run.feed("athanor: launcher: rebooting") == .running)  // the old boot's: before the new kernel
  #expect(run.feed("athanor: warm boot 1") == .running)
  #expect(run.feed("  budget name=boot.loader value=1 unit=ns") == .running)
  #expect(run.feed("athanor: launcher: rebooting") == .passed)
  #expect(run.budgets.count == 1 && run.lines == 3)

  var panicked = NativeRun()
  _ = panicked.feed("athanor: warm boot 2")
  #expect(panicked.feed("athanor: PANIC: exception, vector 4") == .failed("athanor: PANIC: exception, vector 4"))
  #expect(panicked.feed("athanor: launcher: rebooting") != .passed)

  // A failed check is the verdict, once the run has gone to its end.
  var checked = NativeRun()
  _ = checked.feed("athanor: warm boot 1")
  #expect(checked.feed("athanor: desktop-test: FAILED: the menu opens") == .running)
  #expect(checked.feed("athanor: desktop-test: 1 of 2 checks passed, 1 FAILED") == .running)
  #expect(checked.feed("athanor: launcher: rebooting") == .failed("athanor: desktop-test: FAILED: the menu opens"))
}
