# Fails if a release kernel image (D209) still holds a self-test.
#
#   cmake -DNM=<llvm-nm> -DIMAGE=<athanor.elf> -P CheckNoSelfTests.cmake
#
# A test is behind `#if !ATHANOR_RELEASE` in kernel-athanor/kernel/src and
# src-amd64. A symbol of a function named ...SelfTest, or of one of the
# harness's others below, is here only if something in the release still
# reaches it. userbootSelfTest is none, for all its name: it starts userboot.
# A test written into a production function under another name isn't seen,
# nor are the test programs that the kernel's assembly carries.

execute_process(COMMAND ${NM} --defined-only ${IMAGE}
                OUTPUT_VARIABLE symbols RESULT_VARIABLE rc)
if(NOT rc EQUAL 0)
  message(FATAL_ERROR "llvm-nm failed on ${IMAGE}")
endif()

string(REGEX MATCHALL
  "[^ \t\n]*(SelfTest|multiCoreTest|panicTest|panicBesideLock|holdLockIfAsked|frameTableExercise|callStatusReport)[^ \t\n]*"
  found "${symbols}")
list(FILTER found EXCLUDE REGEX "userbootSelfTest")
if(found)
  list(SUBLIST found 0 10 found)
  string(REPLACE ";" " " found "${found}")
  message(FATAL_ERROR
    "${IMAGE} is a release build and holds self-tests: ${found}\n"
    "Put the test and its call behind `#if !ATHANOR_RELEASE`. Find the user with:\n"
    "  ld.lld --why-live=<symbol> ...")
endif()
