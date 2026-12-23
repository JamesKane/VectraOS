# SPDX-License-Identifier: BSD-3-Clause
#
# Tier 1's sysroot (M6c), for the *-vectraos toolchain (tools/toolchain):
# the floor as libsys.a and our libc as libc.a (its pthreads in it, as
# glibc's are since 2.34: no -lpthread), with every swift_* symbol
# made local (the Embedded objects carry weak copies of the runtime's entry
# points, which would otherwise stand in for the full runtime's; the floor
# never calls them, -no-allocations sees to it), an empty libm.a until it
# has functions, compiler-rt's builtins, and our headers with their module
# map (SwiftVectraOSLibc, M6e), and the floor's C interface (td_floor.h,
# which the Swift runtime's executor and Mutex call, M6f, and td_native.h)
# with its modules (TDFloor, TDNative, CroiSyscall), so that a tier 1
# program builds against the sysroot alone.
#
#   cmake -DFLOOR=... -DLIBC=... -DBUILTINS=... -DHEADERS=... -DFLOOR_HEADERS=... -DCROI_HEADERS=...
#         -DKERNEL_HEADERS=... -DATHANOR_HEADERS=... -DOBJCOPY=... -DAR=... -DOUT=...
#         -P sysroot.cmake

file(MAKE_DIRECTORY ${OUT}/usr/lib ${OUT}/usr/include)
# What this writes keeps its time when unchanged: the stdlib's build
# depends on these headers.
function(write_if_different path text)
  file(WRITE ${path}.new "${text}")
  file(COPY_FILE ${path}.new ${path} ONLY_IF_DIFFERENT)
  file(REMOVE ${path}.new)
endfunction()
# The libc's archive has its pthreads in it already (croi_user_floor).
# Their hidden definitions are all Embedded Swift's weak copies of what a
# module uses of another, each in the one object that uses it: made local,
# so that a copy (the pthreads' of the floor's td_wait_bind) doesn't make
# the floor's own definition hidden, which a shared library binds to
# (D124).
foreach(pair "${FLOOR};libsys.a" "${LIBC};libc.a")
  list(GET pair 0 from)
  list(GET pair 1 to)
  execute_process(COMMAND ${OBJCOPY} --wildcard --localize-symbol=swift_* --localize-hidden ${from} ${OUT}/usr/lib/${to}
                  RESULT_VARIABLE r)
  if(NOT r EQUAL 0)
    message(FATAL_ERROR "sysroot: can't make ${to}")
  endif()
endforeach()
file(REMOVE ${OUT}/usr/lib/libm.a)
execute_process(COMMAND ${AR} rc ${OUT}/usr/lib/libm.a)
if(EXISTS "${BUILTINS}")
  file(COPY_FILE ${BUILTINS} ${OUT}/usr/lib/libclang_rt.builtins.a)
endif()
file(COPY ${HEADERS}/ DESTINATION ${OUT}/usr/include FILES_MATCHING PATTERN "*.h")
file(COPY ${FLOOR_HEADERS}/td_floor.h ${FLOOR_HEADERS}/td_utc.h ${FLOOR_HEADERS}/td_stdio.h ${FLOOR_HEADERS}/td_ath.h
     DESTINATION ${OUT}/usr/include)
# The kernel's calls, which td_ath.h and Sys (SysABI) make.
file(COPY ${ATHANOR_HEADERS}/athanor/abi.h DESTINATION ${OUT}/usr/include/athanor)
# td_native.h includes processargs.h from system/sys/host/abi/include; here it is beside syscall.h.
file(READ ${FLOOR_HEADERS}/td_native.h _native)
string(REPLACE "#include <processargs.h>" "#include <croi/processargs.h>" _native "${_native}")
write_if_different(${OUT}/usr/include/td_native.h "${_native}")
# The ABI's headers (D45): croi/syscall.h and the kernel's headers it
# includes, which are the CroiAbi module's in system/sys/host/abi/include's module map
# (td_floor.h includes croi/syscall.h, and the runtime's executor and
# Mutex include td_floor.h).
file(MAKE_DIRECTORY ${OUT}/usr/include/croi)
file(COPY ${CROI_HEADERS}/syscall.h DESTINATION ${OUT}/usr/include/croi)
# runtime.h too (CroiRuntime), for tier 1's builds of tier 0's libraries
# (Loader's segments), and the device registers' mmio.h it includes
# (CroiMMIO).
file(COPY ${CROI_HEADERS}/runtime.h ${CROI_HEADERS}/mmio.h DESTINATION ${OUT}/usr/include/croi)
file(READ ${KERNEL_HEADERS}/module.modulemap _map)
string(REGEX MATCH "module CroiAbi {[^}]*}" _abi "${_map}")
string(REGEX MATCHALL "header \"[^\"]+\"" _lines "${_abi}")
set(_abi_headers "")
foreach(_line ${_lines})
  string(REGEX REPLACE "header \"([^\"]+)\"" "\\1" _header "${_line}")
  file(COPY ${KERNEL_HEADERS}/${_header} DESTINATION ${OUT}/usr/include/croi)
  string(APPEND _abi_headers "  header \"croi/${_header}\"\n")
endforeach()
# The floor's modules and the system calls', after the libc's: tier 0's
# are in the tree's module maps (system/sys/floor/include, user/include),
# whose directories would put croi's time.h before the libc's. CroiAbi
# has the same headers as system/sys/host/abi/include's.
file(READ ${HEADERS}/module.modulemap _map)
write_if_different(${OUT}/usr/include/module.modulemap "${_map}
// Tier 1's (cmake/sysroot.cmake): the floor's C interface and the system calls.
module CroiAbi {
${_abi_headers}  export *
}
module AthanorAbi {
  header \"athanor/abi.h\"
  export *
}
module CroiSyscall {
  header \"croi/syscall.h\"
  export *
}
module CroiRuntime {
  header \"croi/runtime.h\"
  export *
}
module CroiMMIO {
  header \"croi/mmio.h\"
  export *
}
module TDFloor {
  header \"td_floor.h\"
  header \"td_utc.h\"
  export *
}
module TDNative {
  header \"td_native.h\"
  header \"td_stdio.h\"
  export *
}
")
