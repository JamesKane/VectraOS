# Fails if the kernel the loader starts can't be put anywhere: it must be a static PIE, and hold no relocation but RELATIVE ones of
# 8-aligned words, the only kind the loader and a warm boot apply.
#
#   cmake -DOBJDUMP=<llvm-objdump> -DIMAGE=<athanor.elf> -P CheckKernelMoves.cmake

file(READ ${IMAGE} _type OFFSET 16 LIMIT 2 HEX)
if(NOT _type STREQUAL "0300")
  message(FATAL_ERROR "${IMAGE} is no static PIE (e_type ${_type}, not ET_DYN): it would run at its link address only")
endif()
execute_process(COMMAND ${OBJDUMP} -R ${IMAGE} OUTPUT_VARIABLE _relocations RESULT_VARIABLE rc)
if(NOT rc EQUAL 0)
  message(FATAL_ERROR "llvm-objdump failed on ${IMAGE}")
endif()
string(REGEX MATCHALL "[0-9a-f]+ R_[A-Z0-9_]+" _found "${_relocations}")
if(NOT _found)
  message(FATAL_ERROR "no relocation found at all in ${IMAGE}: the check looks at nothing")
endif()
list(FILTER _found EXCLUDE REGEX "[08] R_(AARCH64|X86_64)_RELATIVE$")
if(_found)
  message(FATAL_ERROR "${IMAGE} has relocations neither the loader nor a warm boot applies: ${_found}")
endif()
