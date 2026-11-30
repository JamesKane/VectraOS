// SPDX-License-Identifier: BSD-3-Clause

// `time` is rc's own: it runs what follows it and says how long it took,
// never a program of the image's (the HIG audit's FB1: `time` ran the time
// service's program, which refused for want of a page it was never given).

import Rc
import Testing

@Test func timeRunsTheCommandAndSaysHowLongItTook() {
  let m = files(["/home/a"])
  m.files["/home/a"] = Array("hello\n".utf8)
  let r = rc("time cat a; echo done", m)
  #expect(r.out == "hello\ndone\n")
  #expect(r.err == "time: cat a took 1.23 seconds\n")
}

@Test func timeKeepsTheCommandsStatusAndNotFound() {
  #expect(rc("time false; echo $status").out == "1\n")
  #expect(rc("time nothere").err.hasPrefix("nothere: not found\n"))
}

@Test func timeRunsFunctionsAndBuiltinsToo() {
  #expect(rc("fn f { echo in f }; time f").out == "in f\n")
  #expect(rc("time echo hi").out == "hi\n")
  #expect(rc("whatis time").out == "builtin time\n")
}

@Test func timeWithNoCommandSaysWhatToDo() {
  let r = rc("time; echo $status")
  #expect(r.out == "usage\n")
  #expect(r.err == "time: name the command to time, as in: time ls /lib\n")
}
