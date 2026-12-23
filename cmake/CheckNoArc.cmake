# Fails if a linked kernel image contains the Swift refcounting runtime.
#
#   cmake -DNM=<llvm-nm> -DIMAGE=<kernel.elf> -P CheckNoArc.cmake
#
# The kernel has no heap and counts no references (see CLAUDE.md): a class,
# a box, a stored Swift closure or an Array would. After --gc-sections these
# symbols are only present if something uses them.

execute_process(COMMAND ${NM} --defined-only ${IMAGE}
                OUTPUT_VARIABLE symbols RESULT_VARIABLE rc)
if(NOT rc EQUAL 0)
  message(FATAL_ERROR "llvm-nm failed on ${IMAGE}")
endif()

string(REGEX MATCHALL
  "[ \t](swift_(allocObject|allocBox|allocEmptyBox|retain|retain_n|release|release_n|bridgeObjectRetain|bridgeObjectRelease|isUniquelyReferenced[A-Za-z_]*|deallocObject|deallocClassInstance))\n"
  found "${symbols}")
if(found)
  string(REGEX REPLACE "[ \t\n]+" " " found "${found}")
  message(FATAL_ERROR
    "${IMAGE} uses the Swift refcounting runtime:${found}\n"
    "Classes, stored closures, existentials and copy-on-write collections (Array,\n"
    "String, Dictionary, Set) have no place in the kernel. Use ~Copyable types,\n"
    "@convention(c) functions and counts kept in words. Find the user with:\n"
    "  ld.lld --why-live=<symbol> ...")
endif()
