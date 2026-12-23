# Fails if a linked Embedded Swift program, library or kernel has a destroy function that calls itself.
#
#   cmake -DNM=<llvm-nm> -DOBJDUMP=<llvm-objdump> -DIMAGE=<ELF> -P CheckNoEndlessDestroy.cmake
#
# Swift 6.4 gives the box of an escaping closure that captures another module's ~Copyable value (one with a deinit, or
# holding one) a destroy witness that looks the type's destroy witness up and calls it: itself. Whoever lets go of the
# closure then never returns, and nothing is said. The witness's symbol ends in `wxx`; it is wrong if its body loads the
# witness table before the type's metadata (its second argument), then the table's destroy entry, and goes there.
# arm64, amd64 and rv64.

execute_process(COMMAND ${NM} --defined-only --format=just-symbols ${IMAGE} OUTPUT_VARIABLE symbols RESULT_VARIABLE rc)
if(NOT rc EQUAL 0)
  message(FATAL_ERROR "llvm-nm failed on ${IMAGE}")
endif()
string(REGEX MATCHALL "[^\n]+wxx\n" witnesses "${symbols}")
if(NOT witnesses)
  return()
endif()
string(REPLACE "\n" "" witnesses "${witnesses}")
string(REPLACE ";" "," witnesses "${witnesses}")
execute_process(COMMAND ${OBJDUMP} -d --no-show-raw-insn --no-leading-addr --disassemble-symbols=${witnesses} ${IMAGE}
                OUTPUT_VARIABLE code RESULT_VARIABLE rc)
if(NOT rc EQUAL 0)
  message(FATAL_ERROR "llvm-objdump failed on ${IMAGE}")
endif()

# A line of the function that is none of these (a landing pad, a frame made or undone).
set(_other "[ \t][^\n]*\n")
set(_arm64 "ldur[ \t]+x[0-9]+, \\[x1, #-0x8\\]\n[ \t]+ldr[ \t]+x[0-9]+, \\[x[0-9]+, #0x8\\]\n(${_other})?[ \t]+(br|blr|braaz|blraaz)[ \t]")
set(_amd64 "movq[ \t]+-0x8\\(%rsi\\), %r[a-z0-9]+\n([ \t]+movq[ \t]+0x8\\(%r[a-z0-9]+\\), %r[a-z0-9]+\n(${_other})?[ \t]+(jmp|call)q[ \t]+\\*%|[ \t]+(jmp|call)q[ \t]+\\*0x8\\()")
set(_rv64 "ld[ \t]+a[0-9], -0x8\\(a1\\)\n[ \t]+ld[ \t]+a[0-9], 0x8\\(a[0-9]\\)\n(${_other})?[ \t]+(jr|jalr)[ \t]")
string(REGEX MATCHALL "<[^>\n]+wxx>:\n(${_other})?(${_other})?(${_other})?(${_other})?[ \t]+(${_arm64}|${_amd64}|${_rv64})" found "${code}")
if(found)
  string(REGEX MATCHALL "<[^>\n]+wxx>:" names "${found}")
  string(REGEX REPLACE "[<>:]" "" names "${names}")
  string(REPLACE ";" " " names "${names}")
  message(FATAL_ERROR
    "${IMAGE} has a destroy function that calls itself: ${names}\n"
    "An escaping closure captures a value of that ~Copyable type, which another module defines, and letting go of the\n"
    "closure never ends (Swift 6.4; @frozen doesn't help). Hold the value in a final class of this module, and have the\n"
    "closure capture that (drivers/test/mmio-rng). `swift demangle` names the type.")
endif()
