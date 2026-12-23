# User-mode binaries (K6c's kernel/user split): built with the user flag
# set (CROI_USER_CFLAGS from cmake/arch), not the kernel's, by the same
# clang, into flat binaries the kernel includes (.incbin). K8's loader will
# take ELF files instead.
#
#   croi_user_binary(<out.bin> SOURCES ... LINKER_SCRIPT <ld> [PIC] [INCLUDES ...])
function(croi_user_binary output)
  cmake_parse_arguments(U "PIC" "LINKER_SCRIPT" "SOURCES;INCLUDES" ${ARGN})
  get_filename_component(_name ${output} NAME_WE)
  set(_elf ${CMAKE_CURRENT_BINARY_DIR}/${_name}.elf)
  set(_code -fno-pic -fno-pie -Wl,--no-pie)
  if(U_PIC)
    # Position independent without relocations: PIE code, hidden symbols,
    # linked statically at 0 (everything is PC-relative).
    set(_code -fPIE -fvisibility=hidden -Wl,--no-pie)
  endif()
  set(_includes -I${PROJECT_SOURCE_DIR}/user/include)
  foreach(_i ${U_INCLUDES})
    list(APPEND _includes -I${_i})
  endforeach()
  set(_cflags --target=${CROI_CLANG_TRIPLE} ${CROI_USER_CFLAGS} -std=c23 -O2 -fno-omit-frame-pointer -ffreestanding
              -fno-stack-protector -fno-builtin)
  if(CMAKE_HOST_APPLE AND CROI_ARCH STREQUAL "amd64")
    # clang links x86_64-unknown-none-elf through the host's gcc, which on a
    # Mac is Apple's clang with ld64: compile each source and link with
    # ld.lld ourselves.
    get_filename_component(_bindir ${CMAKE_C_COMPILER} DIRECTORY)
    list(FILTER _code EXCLUDE REGEX "^-Wl,")
    set(_cmds)
    set(_objs)
    set(_n 0)
    foreach(_src ${U_SOURCES})
      set(_o ${CMAKE_CURRENT_BINARY_DIR}/${_name}.${_n}.o)
      list(APPEND _cmds COMMAND ${CMAKE_C_COMPILER} ${_cflags} ${_code} ${_includes} -c ${_src} -o ${_o})
      list(APPEND _objs ${_o})
      math(EXPR _n "${_n} + 1")
    endforeach()
    add_custom_command(OUTPUT ${output}
      ${_cmds}
      COMMAND ${_bindir}/ld.lld -static --no-pie -T ${U_LINKER_SCRIPT} ${_objs} -o ${_elf}
      COMMAND ${CMAKE_OBJCOPY} -O binary ${_elf} ${output}
      DEPENDS ${U_SOURCES} ${U_LINKER_SCRIPT} ${U_INCLUDE_DEPENDS}
      COMMENT "Building user binary ${_name}")
    return()
  endif()
  add_custom_command(OUTPUT ${output}
    COMMAND ${CMAKE_C_COMPILER} --target=${CROI_CLANG_TRIPLE} ${CROI_USER_CFLAGS} -std=c23 -O2 -fno-omit-frame-pointer -ffreestanding
            -fno-stack-protector -fno-builtin -nostdlib -static -fuse-ld=lld ${_code}
            -Wl,-T,${U_LINKER_SCRIPT} ${_includes} ${U_SOURCES} -o ${_elf} -MD -MF ${_elf}.d
    COMMAND ${CMAKE_OBJCOPY} -O binary ${_elf} ${output}
    DEPENDS ${U_SOURCES} ${U_LINKER_SCRIPT}
    DEPFILE ${_elf}.d  # the headers it includes
    COMMENT "Building user binary ${_name}")
endfunction()

# User programs (K8a): ELF executables linked at 0x1000000 with the floor
# (system/sys/floor, D49: entry and the startup block, stdout to the console, the
# heap, threads' blocks and TLS; lib/rt's stack guard and 128-bit
# division) and the libc (system/libc: mem*, stdio, pthreads), from C
# and/or Embedded Swift sources. The launcher loads them (user/lib/loader),
# which takes PIEs: a user program's addresses start at 128 GiB.
set(CROI_FLOOR_DIR ${PROJECT_SOURCE_DIR}/system/sys/floor)
set(CROI_USER_COMMON_CFLAGS --target=${CROI_CLANG_TRIPLE} ${CROI_USER_CFLAGS} -std=c23 -O2 -ffreestanding
    -fno-omit-frame-pointer -ffunction-sections -fdata-sections -fno-pic -fno-pie
    -I${PROJECT_SOURCE_DIR}/user/include -I${PROJECT_SOURCE_DIR}/system/libc/include
    -I${PROJECT_SOURCE_DIR}/kernel/include
               -I${PROJECT_SOURCE_DIR}/kernel-athanor/kernel/include -I${CROI_FLOOR_DIR}/include -I${PROJECT_SOURCE_DIR}/lib/ring)

# croi_user_floor(): builds the floor and the libc once per tree:
# ${CROI_USER_FLOOR} (libfloor.a) and ${CROI_USER_LIBC} (libc.a, its
# pthreads in it, as glibc's are). Three Embedded modules, in the order
# they import each other: LibC (system/libc, V2: the functions under their
# C names, with native/'s C), the Floor, which takes getenv from it, and
# PThread, over the Floor's threads and futexes. All three are
# runtime-free (-no-allocations: they run beneath tier 1's full Swift too,
# M6c). The libc is static-PIE code, which fixed-address programs link too.
function(croi_user_floor)
  set(_dir ${CMAKE_BINARY_DIR}/user-floor)
  set(_libc ${PROJECT_SOURCE_DIR}/system/libc)
  # The stamp every program carries of the kernel's interface (entry/stamp.S, linkmap(6)): it changes when abi-golden.txt does.
  set(_golden ${PROJECT_SOURCE_DIR}/kernel-athanor/tests/abi-golden.txt)
  file(SHA256 ${_golden} _stamp)
  string(SUBSTRING ${_stamp} 0 16 _stamp)
  set(CROI_ABI_STAMP 0x${_stamp} PARENT_SCOPE)
  set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS ${_golden})
  set(_c_sources
    ${CROI_FLOOR_DIR}/runtime.c
    ${CROI_FLOOR_DIR}/stdio.c
    ${PROJECT_SOURCE_DIR}/lib/rt/int128.c
    ${PROJECT_SOURCE_DIR}/lib/rt/stack_protector.c)
  set(_entry ${CROI_FLOOR_DIR}/entry/${CROI_ARCH}.S)
  set(_swift_sources
    ${CROI_FLOOR_DIR}/Start.swift ${CROI_FLOOR_DIR}/Stdout.swift ${CROI_FLOOR_DIR}/Log.swift ${CROI_FLOOR_DIR}/Heap.swift
    ${CROI_FLOOR_DIR}/Thread.swift ${CROI_FLOOR_DIR}/Threads.swift ${CROI_FLOOR_DIR}/Posix.swift
    ${CROI_FLOOR_DIR}/Waits.swift)
  set(_libc_swift
    ${_libc}/string/Memory.swift ${_libc}/string/Strings.swift ${_libc}/string/Strerror.swift
    ${_libc}/stdlib/Stdlib.swift ${_libc}/stdlib/Strtod.swift ${_libc}/stdlib/Errno.swift
    ${_libc}/stdio/Format.swift ${_libc}/stdio/Decimal.swift ${_libc}/stdio/Scan.swift ${_libc}/ctype/Ctype.swift
    ${_libc}/time/Strftime.swift
    ${_libc}/math/Exact.swift ${_libc}/math/Transcendental.swift ${_libc}/math/Inverse.swift
    ${_libc}/math/Power.swift ${_libc}/math/Extras.swift ${_libc}/math/generated/Constants.swift
    ${_libc}/native/Exports.swift ${_libc}/native/Streams.swift)
  set(_libc_c ${_libc}/native/errno.c ${_libc}/native/stdio.c ${_libc}/native/stdlib.c ${_libc}/native/files.c
    ${_libc}/native/dispatch.c ${_libc}/native/tiers.c ${_libc}/native/locale.c
    ${_libc}/native/getopt.c ${_libc}/native/resource.c ${_libc}/native/setjmp-${CROI_ARCH}.S)
  set(_pthread_swift
    ${_libc}/pthread/lib/Condition.swift ${_libc}/pthread/lib/Keys.swift ${_libc}/pthread/lib/Mutex.swift
    ${_libc}/pthread/lib/Once.swift ${_libc}/pthread/lib/RWLock.swift ${_libc}/pthread/lib/Threads.swift
    ${_libc}/pthread/lib/Words.swift ${_libc}/pthread/platform/floor/Platform.swift
    ${_libc}/pthread/native/Exports.swift)
  file(GLOB_RECURSE _headers ${CROI_FLOOR_DIR}/include/* ${PROJECT_SOURCE_DIR}/user/include/croi/*.h
       ${PROJECT_SOURCE_DIR}/kernel/include/*.h ${_libc}/include/* ${_libc}/native/include/*
       ${_libc}/pthread/c/include/*)
  set(_swiftc ${CMAKE_Swift_COMPILER} -target ${CROI_SWIFT_TRIPLE}
      -enable-experimental-feature Embedded -enable-experimental-feature Extern
      -parse-as-library -strict-memory-safety -wmo -Osize -Xfrontend -no-allocations
      -Xfrontend -function-sections ${CROI_DEBUG_SWIFT} -I ${_dir})

  # The libc: PIE code, its module beside the floor's.
  set(_xcc)
  foreach(_f ${CROI_USER_CFLAGS} -fPIE -std=c23 -fno-omit-frame-pointer -I${_libc}/native/include
             -I${_libc}/pthread/c/include -I${PROJECT_SOURCE_DIR}/user/include -I${PROJECT_SOURCE_DIR}/kernel/include -I${PROJECT_SOURCE_DIR}/kernel-athanor/kernel/include
             -I${CROI_FLOOR_DIR}/include)
    list(APPEND _xcc -Xcc ${_f})
  endforeach()
  set(_libc_objects ${_dir}/libc-swift.o)
  # No loop in it may become a call to the functions it defines.
  set(_libc_commands COMMAND ${_swiftc} -Xllvm -disable-loop-idiom-all ${_xcc} -module-name LibC
      -emit-module -emit-module-path ${_dir}/LibC.swiftmodule -c ${_libc_swift} -o ${_dir}/libc-swift.o)
  foreach(_source ${_libc_c})
    get_filename_component(_name ${_source} NAME_WE)
    list(APPEND _libc_commands COMMAND ${CMAKE_C_COMPILER} ${CROI_USER_COMMON_CFLAGS} -fPIE -fstack-protector-strong
         -I${_libc}/include -I${_libc}/native/include -c ${_source} -o ${_dir}/libc-${_name}.o)
    list(APPEND _libc_objects ${_dir}/libc-${_name}.o)
  endforeach()
  add_custom_command(OUTPUT ${_dir}/LibC.swiftmodule ${_libc_objects}
    COMMAND ${CMAKE_COMMAND} -E make_directory ${_dir}
    ${_libc_commands}
    DEPENDS ${_libc_swift} ${_libc_c} ${_headers}
    COMMENT "Building the libc")

  # Two flavors of the floor: fixed-address (ET_EXEC programs) and -fPIE
  # (static PIEs, K11b), libfloor.a and libfloor-pie.a. The first emits
  # its module, for PThread.
  foreach(_flavor "" "-pie")
    set(_objects)
    set(_commands)
    set(_code)
    set(_module)
    if(_flavor STREQUAL "-pie")
      set(_code -fPIE)
    else()
      set(_module -emit-module -emit-module-path ${_dir}/Floor.swiftmodule)
    endif()
    foreach(_source ${_c_sources} ${_entry})
      get_filename_component(_name ${_source} NAME_WE)
      set(_object ${_dir}/${_name}${_flavor}.o)
      set(_protect -fstack-protector-strong)
      if(_name STREQUAL stack_protector)
        set(_protect -fno-stack-protector)
      endif()
      list(APPEND _commands COMMAND ${CMAKE_C_COMPILER} ${CROI_USER_COMMON_CFLAGS} ${_code} ${_protect} -DATH_ABI_STAMP=0x${_stamp}
                                    -c ${_source} -o ${_object})
      list(APPEND _objects ${_object})
    endforeach()
    set(_xcc)
    foreach(_f ${CROI_USER_CFLAGS} ${_code} -std=c23 -fno-omit-frame-pointer -I${_libc}/native/include -I${PROJECT_SOURCE_DIR}/user/include
               -I${PROJECT_SOURCE_DIR}/kernel/include
               -I${PROJECT_SOURCE_DIR}/kernel-athanor/kernel/include -I${CROI_FLOOR_DIR}/include)
      list(APPEND _xcc -Xcc ${_f})
    endforeach()
    list(APPEND _commands COMMAND ${_swiftc} ${_xcc} -module-name Floor ${_module}
         -c ${_swift_sources} -o ${_dir}/floor-swift${_flavor}.o)
    list(APPEND _objects ${_dir}/floor-swift${_flavor}.o)
    set(_outputs ${_dir}/libfloor${_flavor}.a)
    if(_module)
      list(APPEND _outputs ${_dir}/Floor.swiftmodule)
    endif()
    add_custom_command(OUTPUT ${_outputs}
      COMMAND ${CMAKE_COMMAND} -E make_directory ${_dir}
      ${_commands}
      COMMAND ${CMAKE_COMMAND} -E rm -f ${_dir}/libfloor${_flavor}.a
      COMMAND ${CMAKE_AR} rcs ${_dir}/libfloor${_flavor}.a ${_objects}
      DEPENDS ${_c_sources} ${_entry} ${CROI_FLOOR_DIR}/entry/stamp.S ${_swift_sources} ${_headers} ${_dir}/LibC.swiftmodule
      COMMENT "Building the floor${_flavor}")
  endforeach()

  # The pthreads, over the floor; then libc.a.
  set(_xcc)
  foreach(_f ${CROI_USER_CFLAGS} -fPIE -std=c23 -fno-omit-frame-pointer -I${_libc}/pthread/c/include -I${_libc}/native/include
             -I${PROJECT_SOURCE_DIR}/user/include -I${PROJECT_SOURCE_DIR}/kernel/include
               -I${PROJECT_SOURCE_DIR}/kernel-athanor/kernel/include -I${CROI_FLOOR_DIR}/include)
    list(APPEND _xcc -Xcc ${_f})
  endforeach()
  add_custom_command(OUTPUT ${_dir}/libc.a
    COMMAND ${_swiftc} ${_xcc} -module-name PThread -c ${_pthread_swift} -o ${_dir}/pthread-swift.o
    COMMAND ${CMAKE_COMMAND} -E rm -f ${_dir}/libc.a
    COMMAND ${CMAKE_AR} rcs ${_dir}/libc.a ${_libc_objects} ${_dir}/pthread-swift.o
    DEPENDS ${_pthread_swift} ${_libc_objects} ${_dir}/Floor.swiftmodule ${_headers}
    COMMENT "Building the pthreads")
  set(CROI_USER_FLOOR ${_dir}/libfloor.a PARENT_SCOPE)
  set(CROI_USER_FLOOR_PIE ${_dir}/libfloor-pie.a PARENT_SCOPE)
  set(CROI_USER_LIBC ${_dir}/libc.a PARENT_SCOPE)
endfunction()

#   croi_user_program(<out.elf> [PIE] [EXPORT_DYNAMIC] [SYS] [IPC] [SOURCES <c>...] [SWIFT <swift>...]
#                     [MODULES <name>...] [INCLUDES <dir>...] [STACK <bytes>] [NEEDS <lib.so>...] [LIBS <lib.a>...])
# SYS: the program is linked with Sys and the modules it imports (croi_user_sys
# declares them), those its SWIFT files import and MODULES names (a C program's), and what they need. IPC: it declares an
# @IPCLibrary (the macro's plugin, CROI_IPC_PLUGIN) or its C includes
# td_wire.h. INCLUDES: more header directories, for C and Swift's clang.
# NEEDS: shared objects (croi_user_library's) it is linked against, each a
# DT_NEEDED entry its starter loads from bootfs's lib/ and binds before it
# runs (D124); it exports its runtime, as EXPORT_DYNAMIC does, and has no
# interpreter. A note of their build IDs (vx library-note) is linked in,
# so the starter refuses a library from another build.
# LIBS: archives linked after the libc (compiler-rt's builtins, for a C
# program whose long double arithmetic is calls).
function(croi_user_program output)
  cmake_parse_arguments(U "PIE;EXPORT_DYNAMIC;SYS;IPC;UNMARKED" "STACK" "SOURCES;SWIFT;MODULES;INCLUDES;NEEDS;LIBS" ${ARGN})
  # PIE: a static PIE (K11b), linked at 0, loaded at a random base by
  # croi's loaders, which apply its R_*_RELATIVE relocations.
  set(_cpie)
  set(_link -static --image-base=0x1000000)
  set(_runtime ${CROI_USER_FLOOR})
  if(U_PIE)
    set(_cpie -fPIE)
    set(_link -static -pie --no-dynamic-linker -ztext)
    set(_runtime ${CROI_USER_FLOOR_PIE})
  endif()
  # What `vx abi-stamp` checks (kernel-athanor/stamp.cmake).
  set_property(GLOBAL APPEND PROPERTY CROI_USER_PROGRAMS ${output})
  if(NOT U_STACK)
    set(U_STACK 262144)
  endif()
  # Sys and the modules the program imports, and what those need; the Unicode tables String's == and case need, last.
  set(_sys_flags)
  set(_sys_libs)
  set(_unicode)
  set(_exclude)
  if(U_SYS)
    croi_user_imports(_modules "${U_SWIFT}")
    croi_user_module_flags(_sys_flags _sys_libs "Sys;${U_MODULES};${_modules}")
    get_filename_component(_toolchain ${CMAKE_Swift_COMPILER} DIRECTORY)
    set(_unicode ${_toolchain}/../lib/swift/embedded/${CROI_SWIFT_TRIPLE}/libswiftUnicodeDataTables.a)
    foreach(_a ${_sys_libs} ${_unicode})
      get_filename_component(_a ${_a} NAME)
      list(APPEND _exclude --exclude-libs=${_a})
    endforeach()
  endif()
  set(_includes)
  set(_ipc_flags)
  set(_ipc_depends)
  if(U_IPC)
    list(APPEND U_INCLUDES ${PROJECT_SOURCE_DIR}/system/ipc/c/include)
    set(_ipc_flags -load-plugin-executable "${CROI_IPC_PLUGIN}\#IPCMacros")
    set(_ipc_depends vx ${CROI_IPC_PLUGIN})
  endif()
  foreach(_i ${U_INCLUDES})
    list(APPEND _includes -I${_i})
  endforeach()
  get_filename_component(_name ${output} NAME_WE)
  string(MAKE_C_IDENTIFIER ${_name} _module_name)
  set(_dir ${CMAKE_CURRENT_BINARY_DIR}/${_name}.dir)
  # EXPORT_DYNAMIC: a dynamic section with no relocations (a program that
  # hosts dlopen'd libraries); the loaders take it as a symbol table. Its
  # runtime (the floor and the libc) is linked whole, so a library finds
  # any of it there: one heap, one of everything. Sys and Ld
  # (SYS) are linked as needed and not exported (--exclude-libs): a library
  # compiles in what it uses of Sys, and exported, their unused functions
  # would stay.
  # (lld makes a dynamic section for a non-PIC executable only when a
  # shared object is linked: an empty one, --as-needed, so no DT_NEEDED.)
  set(_dynamic_commands)
  set(_dynamic_inputs)
  set(_whole)
  set(_whole_end)
  if(U_EXPORT_DYNAMIC)
    set(_link --image-base=0x1000000 --export-dynamic ${_exclude} --no-dynamic-linker)
    if(U_PIE)
      set(_link -pie --export-dynamic ${_exclude} --no-dynamic-linker -ztext)
    endif()
    set(_dynamic_commands
        COMMAND ${CMAKE_C_COMPILER} --target=${CROI_CLANG_TRIPLE} -c -x c /dev/null -o ${_dir}/empty.o
        COMMAND ${CMAKE_LINKER} -shared -soname=libempty.so ${_dir}/empty.o -o ${_dir}/libempty.so)
    set(_dynamic_inputs --as-needed ${_dir}/libempty.so)
    set(_whole --whole-archive)
    set(_whole_end --no-whole-archive)
  endif()
  if(U_NEEDS)
    set(_link --export-dynamic ${_exclude} --no-dynamic-linker -ztext)
    if(U_PIE)
      list(PREPEND _link -pie)
    else()
      list(PREPEND _link --image-base=0x1000000)
    endif()
    set(_dynamic_commands)
    set(_dynamic_inputs ${U_NEEDS})
    set(_whole --whole-archive)
    set(_whole_end --no-whole-archive)
  endif()
  set(_objects)
  set(_commands)
  foreach(_source ${U_SOURCES})
    get_filename_component(_base ${_source} NAME_WE)
    list(APPEND _commands COMMAND ${CMAKE_C_COMPILER} ${CROI_USER_COMMON_CFLAGS} ${_cpie} -fstack-protector-strong ${_includes}
                                  -c ${_source} -o ${_dir}/${_base}.o)
    list(APPEND _objects ${_dir}/${_base}.o)
  endforeach()
  croi_library_note(${_dir} "${U_NEEDS}" _commands _objects _note_depends)
  if(U_SWIFT)
    # The user-mode flags (not the kernel's -mno-sse and friends); C
    # declarations come from user/include/module.modulemap (CroiRuntime),
    # the floor's (system/sys/floor/include) and the libc's.
    set(_xcc)
    foreach(_f ${CROI_USER_CFLAGS} ${_cpie} -std=c23 -fno-omit-frame-pointer -I${PROJECT_SOURCE_DIR}/user/include
               -I${PROJECT_SOURCE_DIR}/system/libc/include
               -I${PROJECT_SOURCE_DIR}/kernel/include
               -I${PROJECT_SOURCE_DIR}/kernel-athanor/kernel/include -I${CROI_FLOOR_DIR}/include ${_includes})
      list(APPEND _xcc -Xcc ${_f})
    endforeach()
    set(_strict -strict-memory-safety -Werror StrictMemorySafety)
    if(U_UNMARKED)
      set(_strict)
    endif()
    list(APPEND _commands COMMAND ${CMAKE_Swift_COMPILER} -target ${CROI_SWIFT_TRIPLE}
         -enable-experimental-feature Embedded -enable-experimental-feature Lifetimes -enable-experimental-feature Extern
         -parse-as-library ${_strict} -wmo -Osize
         -Xfrontend -function-sections -module-name ${_module_name} ${_sys_flags} ${_ipc_flags} ${_xcc}
         -c ${U_SWIFT} -o ${_dir}/${_name}-swift.o)
    list(APPEND _objects ${_dir}/${_name}-swift.o)
  endif()
  add_custom_command(OUTPUT ${output}
    COMMAND ${CMAKE_COMMAND} -E make_directory ${_dir}
    ${_commands}
    ${_dynamic_commands}
    COMMAND ${CMAKE_LINKER} ${_link} -e _start -zseparate-loadable-segments
            -zmax-page-size=4096 -znoexecstack -zstack-size=${U_STACK} --gc-sections --build-id=sha1
            ${_objects} ${_sys_libs} ${_whole} ${_runtime} ${CROI_USER_LIBC} ${_whole_end} ${_dynamic_inputs} ${U_LIBS} ${_unicode}
            -o ${output}
    COMMAND ${CMAKE_COMMAND} -DIMAGE=${output} -P ${PROJECT_SOURCE_DIR}/cmake/CheckNoPlaceholder.cmake
    COMMAND ${CMAKE_COMMAND} -DNM=${CROI_TOOLCHAIN_DIR}/usr/bin/llvm-nm -DOBJDUMP=${CROI_TOOLCHAIN_DIR}/usr/bin/llvm-objdump
            -DIMAGE=${output} -P ${PROJECT_SOURCE_DIR}/cmake/CheckNoEndlessDestroy.cmake
    DEPENDS ${U_SOURCES} ${U_SWIFT} ${_sys_libs} ${_runtime} ${CROI_USER_LIBC} ${_ipc_depends} ${U_NEEDS} ${_note_depends}
            ${PROJECT_SOURCE_DIR}/cmake/CheckNoPlaceholder.cmake ${PROJECT_SOURCE_DIR}/cmake/CheckNoEndlessDestroy.cmake
            ${PROJECT_SOURCE_DIR}/user/include/module.modulemap
    COMMENT "Building user program ${_name}")
endfunction()

#   croi_user_library(<lib<name>.so> [SYS] [IPC] [ONONE] [SOURCES <c>...] [SWIFT <swift>...] [DEFINES <name>...]
#                     [NEEDS <lib.so>...])
# A shared object for bootfs's lib/, which dlopen (system/ld) loads or a
# program is linked against (D124): position-independent code linked with
# only its own sources, its TLS reached by initial-exec (static TLS, all a
# loaded set has). What it uses of the libc and the floor it takes from the
# program it's loaded into, an EXPORT_DYNAMIC or NEEDS one; what it uses of
# Sys and other modules (SYS) it has itself, the kernel calls among it.
# Its Swift module is named after it. IPC: the
# macros (@HotState's, hotreload(2)); DEFINES: compilation conditions;
# ONONE: unoptimized, as a hot image is (a development build, rebuilt
# while the program runs; a release links its code into the program).
# NEEDS: the libraries it needs, each a DT_NEEDED entry, with a note of
# their build IDs, as a program's. Its intermediate files go beside it, so
# two builds of one library can sit in different directories.
function(croi_user_library output)
  cmake_parse_arguments(U "SYS;IPC;ONONE" "" "SOURCES;SWIFT;DEFINES;NEEDS" ${ARGN})
  set(_opt -Osize)
  if(U_ONONE)
    set(_opt -Onone)
  endif()
  get_filename_component(_name ${output} NAME_WE)
  string(REGEX REPLACE "^lib" "" _module ${_name})
  get_filename_component(_out_dir ${output} DIRECTORY)
  set(_dir ${_out_dir}/${_name}.dir)
  set(_sys_flags)
  set(_sys_depends)
  set(_sys_archives)
  if(U_SYS)
    croi_user_imports(_modules "${U_SWIFT}")
    croi_user_module_flags(_sys_flags _sys_depends "Sys;${_modules}")
    set(_sys_archives ${_sys_depends})
  endif()
  if(U_IPC)
    list(APPEND _sys_flags -load-plugin-executable "${CROI_IPC_PLUGIN}\#IPCMacros")
    list(APPEND _sys_depends ${CROI_IPC_PLUGIN})
  endif()
  # The stamp of the kernel's interface, which `vx abi-stamp` checks: it may be loaded from a volume (hotreload(2)).
  set_property(GLOBAL APPEND PROPERTY CROI_USER_PROGRAMS ${output})
  set(_stamp_source ${CROI_FLOOR_DIR}/entry/stamp.S)
  set(_c_defines)
  foreach(_d ${U_DEFINES})
    list(APPEND _sys_flags -D${_d})
    list(APPEND _c_defines -D${_d})
  endforeach()
  set(_objects ${_dir}/stamp.o)
  set(_commands COMMAND ${CMAKE_C_COMPILER} ${CROI_USER_COMMON_CFLAGS} -DATH_ABI_NOTE_ONLY -DATH_ABI_STAMP=${CROI_ABI_STAMP}
                        -c ${_stamp_source} -o ${_dir}/stamp.o)
  foreach(_source ${U_SOURCES})
    get_filename_component(_base ${_source} NAME_WE)
    list(APPEND _commands COMMAND ${CMAKE_C_COMPILER} ${CROI_USER_COMMON_CFLAGS} -fPIC -ftls-model=initial-exec
                                  -fstack-protector-strong ${_c_defines} -c ${_source} -o ${_dir}/${_base}.o)
    list(APPEND _objects ${_dir}/${_base}.o)
  endforeach()
  croi_library_note(${_dir} "${U_NEEDS}" _commands _objects _note_depends)
  if(U_SWIFT)
    set(_xcc)
    foreach(_f ${CROI_USER_CFLAGS} -fPIC -ftls-model=initial-exec -std=c23 -fno-omit-frame-pointer
               -I${PROJECT_SOURCE_DIR}/user/include -I${PROJECT_SOURCE_DIR}/system/libc/include
               -I${PROJECT_SOURCE_DIR}/kernel/include
               -I${PROJECT_SOURCE_DIR}/kernel-athanor/kernel/include -I${CROI_FLOOR_DIR}/include)
      list(APPEND _xcc -Xcc ${_f})
    endforeach()
    list(APPEND _commands COMMAND ${CMAKE_Swift_COMPILER} -target ${CROI_SWIFT_TRIPLE}
         -enable-experimental-feature Embedded -enable-experimental-feature Lifetimes -enable-experimental-feature Extern
         -parse-as-library -strict-memory-safety -Werror StrictMemorySafety -wmo ${_opt}
         -Xfrontend -function-sections -module-name ${_module} ${_sys_flags} ${_xcc}
         -c ${U_SWIFT} -o ${_dir}/${_name}-swift.o)
    list(APPEND _objects ${_dir}/${_name}-swift.o)
  endif()
  add_custom_command(OUTPUT ${output}
    COMMAND ${CMAKE_COMMAND} -E make_directory ${_dir}
    ${_commands}
    COMMAND ${CMAKE_LINKER} -shared -soname=${_name}.so -zseparate-loadable-segments -zmax-page-size=4096
            -znoexecstack -ztext --gc-sections --build-id=sha1 --exclude-libs=ALL ${_objects} ${_sys_archives} ${U_NEEDS} -o ${output}
    COMMAND ${CMAKE_COMMAND} -DIMAGE=${output} -P ${PROJECT_SOURCE_DIR}/cmake/CheckNoPlaceholder.cmake
    COMMAND ${CMAKE_COMMAND} -DNM=${CROI_TOOLCHAIN_DIR}/usr/bin/llvm-nm -DOBJDUMP=${CROI_TOOLCHAIN_DIR}/usr/bin/llvm-objdump
            -DIMAGE=${output} -P ${PROJECT_SOURCE_DIR}/cmake/CheckNoEndlessDestroy.cmake
    DEPENDS ${U_SOURCES} ${U_SWIFT} ${_stamp_source} ${_sys_depends} ${U_NEEDS} ${_note_depends}
            ${PROJECT_SOURCE_DIR}/cmake/CheckNoPlaceholder.cmake ${PROJECT_SOURCE_DIR}/cmake/CheckNoEndlessDestroy.cmake
            ${PROJECT_SOURCE_DIR}/user/include/module.modulemap
    COMMENT "Building user library ${_name}")
endfunction()

# croi_library_note(<dir> <needs> <commands> <objects> <depends>): for an
# object linked against the libraries <needs> (D124), the commands that
# write their build IDs' note as C (vx library-note) and compile it, added
# to the lists named <commands> and <objects>; <depends> is set to what
# they need. Nothing without libraries.
function(croi_library_note dir needs commands objects depends)
  set(${depends} "" PARENT_SCOPE)
  if(NOT needs)
    return()
  endif()
  set(_c ${${commands}})
  list(APPEND _c COMMAND ${VX} library-note ${dir}/libraries.c ${needs}
                 COMMAND ${CMAKE_C_COMPILER} ${CROI_USER_COMMON_CFLAGS} -c ${dir}/libraries.c -o ${dir}/libraries.o)
  set(_o ${${objects}})
  list(APPEND _o ${dir}/libraries.o)
  set(${commands} "${_c}" PARENT_SCOPE)
  set(${objects} "${_o}" PARENT_SCOPE)
  set(${depends} vx PARENT_SCOPE)
endfunction()

# croi_user_module(<Name> [IPC] [RECURSE] [UNMARKED] [UNPORTED] SWIFT <file|directory>... [SOURCES <c|S>...] [INCLUDES <dir>...]):
# an Embedded Swift module user programs import, in ${CMAKE_BINARY_DIR}/user-sys/<Name>/: its .swiftmodule and lib<Name>.a,
# built only for a program that imports it, itself or through another module. A directory gives its *.swift files (RECURSE: those of
# its subdirectories too). What it needs is what its files import among the modules declared before it (CMake configures again when
# one of them changes). IPC: it uses the macros. SOURCES: C or
# assembly in its archive. INCLUDES: directories of C headers and their module maps, for it and all that import it.
# UNMARKED: its unsafe uses aren't all marked, so they are not errors. UNPORTED: it, or a module it needs, still calls Croi's
# API, so it does not build yet. Static-PIE code, which fixed-address programs link too.
function(croi_user_module name)
  cmake_parse_arguments(M "IPC;RECURSE;UNMARKED;UNPORTED" "" "SWIFT;SOURCES;INCLUDES" ${ARGN})
  set(_swift)
  foreach(_s ${M_SWIFT})
    if(NOT IS_ABSOLUTE ${_s})
      set(_s ${PROJECT_SOURCE_DIR}/${_s})
    endif()
    if(IS_DIRECTORY ${_s})
      if(M_RECURSE)
        file(GLOB_RECURSE _files CONFIGURE_DEPENDS ${_s}/*.swift)
      else()
        file(GLOB _files CONFIGURE_DEPENDS ${_s}/*.swift)
      endif()
      list(APPEND _swift ${_files})
    else()
      list(APPEND _swift ${_s})
    endif()
  endforeach()
  croi_user_imports(_modules "${_swift}")
  croi_user_module_flags(_flags _archives "${_modules}")
  set(_includes)
  foreach(_i ${M_INCLUDES})
    list(APPEND _includes ${PROJECT_SOURCE_DIR}/${_i})
    list(APPEND _flags -Xcc -I${PROJECT_SOURCE_DIR}/${_i})
  endforeach()
  set(_dir ${CMAKE_BINARY_DIR}/user-sys/${name})
  set(_xcc)
  foreach(_f ${CROI_USER_CFLAGS} -fPIE -std=c23 -fno-omit-frame-pointer -I${PROJECT_SOURCE_DIR}/user/include
             -I${PROJECT_SOURCE_DIR}/system/libc/include -I${PROJECT_SOURCE_DIR}/kernel/include
             -I${PROJECT_SOURCE_DIR}/kernel-athanor/kernel/include -I${CROI_FLOOR_DIR}/include)
    list(APPEND _xcc -Xcc ${_f})
  endforeach()
  set(_strict -strict-memory-safety -Werror StrictMemorySafety)
  if(M_UNMARKED)
    set(_strict)
  endif()
  set(_depends)
  if(M_IPC)
    list(APPEND _flags -load-plugin-executable "${CROI_IPC_PLUGIN}\#IPCMacros")
    list(APPEND _depends vx ${CROI_IPC_PLUGIN})
  endif()
  set(_objects ${_dir}/${name}.o)
  set(_commands)
  foreach(_source ${M_SOURCES})
    get_filename_component(_base ${_source} NAME_WE)
    set(_c_includes)
    foreach(_i ${_includes})
      list(APPEND _c_includes -I${_i})
    endforeach()
    list(APPEND _commands COMMAND ${CMAKE_C_COMPILER} ${CROI_USER_COMMON_CFLAGS} -fPIE -fstack-protector-strong ${_c_includes}
                                  -c ${PROJECT_SOURCE_DIR}/${_source} -o ${_dir}/${_base}-c.o)
    list(APPEND _objects ${_dir}/${_base}-c.o)
    list(APPEND _depends ${PROJECT_SOURCE_DIR}/${_source})
  endforeach()
  file(GLOB_RECURSE _headers ${CROI_FLOOR_DIR}/include/* ${PROJECT_SOURCE_DIR}/user/include/* ${PROJECT_SOURCE_DIR}/kernel/include/*.h
       ${PROJECT_SOURCE_DIR}/kernel-athanor/kernel/include/athanor/*.h ${PROJECT_SOURCE_DIR}/system/sys/abi/include/*)
  foreach(_i ${_includes})
    file(GLOB_RECURSE _more ${_i}/*)
    list(APPEND _headers ${_more})
  endforeach()
  add_custom_command(OUTPUT ${_dir}/lib${name}.a ${_dir}/${name}.swiftmodule
    COMMAND ${CMAKE_COMMAND} -E make_directory ${_dir}
    COMMAND ${CMAKE_Swift_COMPILER} -target ${CROI_SWIFT_TRIPLE} -enable-experimental-feature Embedded
            -enable-experimental-feature Lifetimes -enable-experimental-feature Extern -parse-as-library ${_strict} -wmo -Osize
            -Xfrontend -function-sections ${CROI_DEBUG_SWIFT} ${_xcc} ${_flags} -module-name ${name}
            -emit-module -emit-module-path ${_dir}/${name}.swiftmodule -c ${_swift} -o ${_dir}/${name}.o
    ${_commands}
    COMMAND ${CMAKE_COMMAND} -E rm -f ${_dir}/lib${name}.a
    COMMAND ${CMAKE_AR} rcs ${_dir}/lib${name}.a ${_objects}
    DEPENDS ${_swift} ${_archives} ${_headers} ${_depends}
    COMMENT "Building the user module ${name}")
  # All it needs, itself last, and the header directories.
  set(_closure)
  foreach(_m ${_modules})
    get_property(_of GLOBAL PROPERTY CROI_USER_MODULE_${_m}_CLOSURE)
    get_property(_dirs GLOBAL PROPERTY CROI_USER_MODULE_${_m}_INCLUDES)
    list(APPEND _closure ${_of})
    list(APPEND _includes ${_dirs})
  endforeach()
  list(APPEND _closure ${name})
  list(REMOVE_DUPLICATES _closure)
  list(REMOVE_DUPLICATES _includes)
  set_property(GLOBAL PROPERTY CROI_USER_MODULE_${name}_CLOSURE ${_closure})
  set_property(GLOBAL PROPERTY CROI_USER_MODULE_${name}_INCLUDES ${_includes})
  set_property(GLOBAL APPEND PROPERTY CROI_USER_MODULES ${name})
  if(NOT M_UNPORTED)
    set_property(GLOBAL APPEND PROPERTY CROI_USER_MODULES_PORTED ${name})
  endif()
endfunction()

# croi_user_imports(<out> <swift files>): the declared modules the files import.
function(croi_user_imports out files)
  set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS ${files})
  get_property(_declared GLOBAL PROPERTY CROI_USER_MODULES)
  set(_found)
  foreach(_file ${files})
    file(STRINGS ${_file} _lines REGEX "^[ \t]*(@[A-Za-z_]+(\\([A-Za-z]+\\))?[ \t]+)*((public|internal|private|package)[ \t]+)?import[ \t]+[A-Za-z0-9_]+")
    foreach(_line ${_lines})
      string(REGEX REPLACE "^.*import[ \t]+([A-Za-z0-9_]+).*$" "\\1" _import "${_line}")
      if(_import IN_LIST _declared)
        list(APPEND _found ${_import})
      endif()
    endforeach()
  endforeach()
  list(REMOVE_DUPLICATES _found)
  set(${out} "${_found}" PARENT_SCOPE)
endfunction()

# croi_user_module_flags(<flags> <archives> <modules>): swiftc's flags to import the modules and all they need, and their archives.
function(croi_user_module_flags flags archives modules)
  set(_flags)
  set(_archives)
  set(_all)
  set(_includes)
  foreach(_m ${modules})
    get_property(_closure GLOBAL PROPERTY CROI_USER_MODULE_${_m}_CLOSURE)
    get_property(_dirs GLOBAL PROPERTY CROI_USER_MODULE_${_m}_INCLUDES)
    list(APPEND _all ${_closure})
    list(APPEND _includes ${_dirs})
  endforeach()
  list(REMOVE_DUPLICATES _all)
  list(REMOVE_DUPLICATES _includes)
  foreach(_m ${_all})
    list(APPEND _flags -I ${CMAKE_BINARY_DIR}/user-sys/${_m})
    list(APPEND _archives ${CMAKE_BINARY_DIR}/user-sys/${_m}/lib${_m}.a)
  endforeach()
  foreach(_i ${_includes})
    list(APPEND _flags -Xcc -I${_i})
  endforeach()
  set(${flags} "${_flags}" PARENT_SCOPE)
  set(${archives} "${_archives}" PARENT_SCOPE)
endfunction()

# croi_user_sys(): declares the modules programs built with SYS may import, once per tree, each after what it needs: the one ring, Sys (system/sys: the
# typed API over Athanor's calls, on the floor), IPC and Node over it, and the libraries of drivers, services and apps.
function(croi_user_sys)
  # Sys: the ABI's values, and the API on the floor (backend/floor; backend/bare is for programs without it).
  croi_user_module(SysABI SWIFT system/sys/abi INCLUDES system/sys/abi/include)
  croi_user_module(Ring UNMARKED SWIFT lib/ring/Ring)
  croi_user_module(Sys UNMARKED SWIFT system/sys/api system/sys/backend/native system/sys/backend/floor
                   SOURCES system/sys/backend/native/words.c system/sys/backend/native/call_${CROI_ARCH}.S)
  # The trace points (system/trace: its format, the writer, and a session that gives programs regions to write); IPC (system/ipc: the wire,
  # and the runtime @IPCLibrary's code calls), and Node (the protocol, NodeTree, namespaces and /srv).
  croi_user_module(TraceFormat SWIFT system/trace/format)
  croi_user_module(Trace SWIFT system/trace/writer/Trace.swift system/trace/writer/native/Region.swift INCLUDES system/trace/c/include)
  croi_user_module(TraceSession SWIFT system/trace/session)
  croi_user_module(IPCWire UNMARKED SWIFT system/ipc/wire)
  croi_user_module(IPC IPC UNMARKED SWIFT system/ipc/runtime)
  croi_user_module(Node IPC UNMARKED SWIFT system/node/lib)
  # Records and formats: the one record format (D86), the manual's pages, ndb's (D109), manifests and the launcher (D65), a program's
  # segments and libraries (user/lib/loader, system/ld).
  croi_user_module(Directives SWIFT system/directives/lib)
  croi_user_module(Guide SWIFT system/guide/lib)
  croi_user_module(NdbFile SWIFT system/ndb/lib)
  croi_user_module(Loader UNMARKED SWIFT lib/elf/Elf system/ld/lib user/lib/loader)
  croi_user_module(Ld UNMARKED SWIFT system/ld/native)
  # Drivers: the driver host and the bus manager's PCI (D74), virtio, and the device classes.
  croi_user_module(DriverHost UNMARKED SWIFT drivers/host/Device.swift drivers/host/DMA.swift drivers/host/DMAMemory.swift drivers/host/Granted.swift
                   drivers/host/PCI.swift drivers/host/Providers.swift drivers/host/Registers.swift drivers/host/HostShutdown.swift drivers/host/Notice.swift)
  croi_user_module(DevMgrPCI UNMARKED SWIFT drivers/devmgr/pci/PCI.swift drivers/devmgr/pci/Ecam.swift drivers/devmgr/pci/FunctionStop.swift drivers/devmgr/pci/BusManager.swift
                   drivers/devmgr/pci/RootLease.swift)
  # What the launcher serves and keeps itself: /proc and crash records (on the volume, by the fs service's protocols).
  croi_user_module(Proc SWIFT services/proc/lib)
  croi_user_module(CrashLog SWIFT lib/crashlog/CrashLog)
  croi_user_module(CrashD SWIFT services/crashd/lib)
  croi_user_module(Fs IPC SWIFT services/fs/lib)
  croi_user_module(Launch IPC UNMARKED SWIFT system/launch/lib system/launch/native)
  croi_user_module(PCI SWIFT drivers/bus/pci/lib)
  croi_user_module(TDACPI SWIFT drivers/bus/acpi/lib)
  croi_user_module(Fdt SWIFT lib/fdt/Fdt)
  croi_user_module(DeviceTreeBus SWIFT drivers/bus/dt/lib)
  croi_user_module(DevMgr UNMARKED SWIFT drivers/devmgr/lib drivers/devmgr/native)
  croi_user_module(Virtio SWIFT drivers/virtio/lib)
  croi_user_module(InputDevice SWIFT drivers/input/lib)
  croi_user_module(Sd SWIFT drivers/block/lib)
  croi_user_module(AudioDevice IPC SWIFT drivers/audio/lib)
  croi_user_module(DisplayDevice IPC SWIFT drivers/display/lib)
  croi_user_module(VirtioGPU SWIFT drivers/display/virtio-gpu/lib)
  croi_user_module(GPUDevice IPC SWIFT drivers/gpu/lib)
  croi_user_module(I2CBus IPC SWIFT drivers/i2c/lib)
  croi_user_module(SPIBus IPC SWIFT drivers/spi/lib)
  croi_user_module(NetClass SWIFT drivers/net/lib)
  # The crypto (D89), with AES in the CPU's instructions (crypto/accel, D153); the network stack, /net's protocols over it (D79), names,
  # 9gate (D77, D78), TLS (D190), factotum (D75), cpu (D77) and the swarm (D152).
  croi_user_module(TDCrypto SWIFT crypto/lib SOURCES crypto/accel/aes.c INCLUDES crypto/accel/include)
  croi_user_module(Net SWIFT services/net/lib)
  croi_user_module(IP SWIFT services/net/ip)
  croi_user_module(Ndb SWIFT services/ndb/lib)
  croi_user_module(NineP SWIFT services/9gate/p9)
  croi_user_module(Noise SWIFT services/9gate/noise)
  croi_user_module(TLS SWIFT system/tls/lib)
  croi_user_module(Factotum IPC SWIFT services/factotum/lib)
  # POSIX's files over the namespace and posix_spawn, with the C names, and the shell's language.
  croi_user_module(FDIO UNMARKED SWIFT system/fdio/lib system/fdio/native/Startup.swift system/fdio/native/Exports.swift system/fdio/native/Fts.swift
                   system/fdio/native/Programs.swift system/fdio/native/Spawn.swift
                   SOURCES system/fdio/native/open.c system/fdio/native/nftw.c)
  croi_user_module(Rc UNMARKED SWIFT shell/rc/lib)
  croi_user_module(Gate SWIFT services/9gate/lib)
  croi_user_module(CpuProtocol SWIFT services/cpu/protocol)
  croi_user_module(CpuServer SWIFT services/cpu/lib)
  croi_user_module(Swarm SWIFT services/swarm/lib)
  # Unicode, Taisce (the one file system, D8) and its server; text, themes and the UI kit's core; settings.
  croi_user_module(TDUnicode RECURSE SWIFT text/unicode/lib)
  croi_user_module(Taisce SWIFT fs/taisce/lib)
  croi_user_module(FsServer IPC SWIFT services/fs/server)
  croi_user_module(Fat32 SWIFT fs/fat32/lib)
  croi_user_module(FatFsServer IPC SWIFT services/fatfs/server)
  croi_user_module(DiskTool SWIFT drivers/block/disk/lib)
  croi_user_module(InstallPlan SWIFT system/install/lib)
  croi_user_module(BootSlot SWIFT lib/bootslot/BootSlot)
  croi_user_module(UpdatePlan SWIFT system/update/lib)
  croi_user_module(OpenType SWIFT text/opentype/lib)
  croi_user_module(Shape SWIFT text/shape/lib)
  croi_user_module(Raster SWIFT text/raster/lib)
  croi_user_module(MSDF SWIFT text/msdf/lib)
  croi_user_module(GlyphAtlas SWIFT text/atlas/lib)
  croi_user_module(Light SWIFT ui/light/lib)
  croi_user_module(PixelKernels SWIFT ui/kernels/lib)
  croi_user_module(TextLayout SWIFT text/layout/lib)
  croi_user_module(Themes SWIFT ui/theme/lib)
  croi_user_module(AccessTree SWIFT ui/access/lib)
  croi_user_module(UICore RECURSE SWIFT ui/core/lib)
  croi_user_module(Settings SWIFT system/settings/lib)
  # Services: the keyboard, mouse, audio graph, Radharc's protocol, the console and the plumber.
  croi_user_module(Kbdfs SWIFT services/kbdfs/lib)
  croi_user_module(Mouse SWIFT services/mouse/lib)
  croi_user_module(AudioMix SWIFT services/audio/lib)
  croi_user_module(Radharc IPC SWIFT services/radharc/lib)
  croi_user_module(Console RECURSE SWIFT services/console/lib)
  croi_user_module(Plumber SWIFT services/plumber/lib)
  # The SDK's core (sdk(2)), hot reload (D122) and the codecs.
  croi_user_module(VX UNMARKED SWIFT sdk/core sdk/native)
  croi_user_module(Hot UNMARKED IPC SWIFT sdk/hot sdk/hot/native)
  croi_user_module(Codecs RECURSE SWIFT codecs/lib)
  # The GPU stack (D121): the class's client, Vulkan's bindings over our loader, Venus and its client driver, the core (D174) and its
  # backend over Vulkan, Loinnir's drawing (UIGPU, D193) and Radharc's.
  croi_user_module(GPUClient SWIFT drivers/gpu/client)
  croi_user_module(VulkanLoader RECURSE SWIFT graphics/vulkan/loader INCLUDES graphics/vulkan/c/include)
  croi_user_module(Vulkan SWIFT graphics/vulkan/swift/Vulkan.swift graphics/vulkan/swift/generated graphics/vulkan/swift/native)
  croi_user_module(Venus RECURSE SWIFT graphics/venus/lib INCLUDES graphics/vulkan/c/include graphics/venus/c/include)
  croi_user_module(VenusDriver RECURSE SWIFT graphics/venus/driver)
  croi_user_module(VulkanDriversNative SWIFT graphics/vulkan/drivers/native graphics/vulkan/drivers/venus)
  croi_user_module(GPUCore SWIFT graphics/core)
  croi_user_module(GPUCoreVulkan SWIFT graphics/core/vulkan graphics/core/vulkan/native)
  croi_user_module(GPUCoreMali SWIFT graphics/core/mali/lib graphics/core/mali/native graphics/mali/lib graphics/compiler/spirv graphics/compiler/ir
                   graphics/compiler/passes graphics/compiler/valhall graphics/compiler/valhall/backend/lib)
  croi_user_module(Loinnir SWIFT graphics/loinnir/lib graphics/loinnir/native)
  croi_user_module(RadharcGPU RECURSE SWIFT services/radharc/gpu)
  croi_user_module(UIGPULowering SWIFT ui/gpu/lowering)
  croi_user_module(UIGPU SWIFT ui/gpu/lib ui/gpu/generated)
  # All that build: ninja user-modules.
  get_property(_declared GLOBAL PROPERTY CROI_USER_MODULES_PORTED)
  croi_user_module_flags(_flags _archives "${_declared}")
  add_custom_target(user-modules DEPENDS ${_archives})
endfunction()
