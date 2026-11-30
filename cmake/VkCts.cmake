# SPDX-License-Identifier: BSD-3-Clause
#
# The Khronos Vulkan CTS (vk-cts(8), D205): deqp-vk, ported as a tier 1 C++ program from its pinned release in
# .cache/ports/vk-cts with our patch series applied (ports/vk-cts: fetch.sh, apply-patches.sh), and vkcts-run, the
# program that runs its cases one batch at a time. The sources are the ones the CTS's own build compiles for the
# subset's test groups (ports/vk-cts/sources.txt, written from that build), plus its tcuMain.cpp, its test package's
# entry point and our platform (patch 0004): no glslang and no SPIRV-Tools, since the shaders are SPIR-V made on the
# host beforehand (ports/vk-cts/programs.sh, patch 0003). It reaches Vulkan through vkGetInstanceProcAddr alone,
# linked as vkmark is: against the Vulkan layer's registry. Its data are lib/vk-cts in the images that run it: the
# SPIR-V (vulkan/prebuilt) and the case lists.
#
# Included by croi_tier1 (cmake/Tier1.cmake) when the port's source is present and the layer is built; uses its
# variables (_clang, _lib, _core_so, _t1_so, _shared_libs...).
#   croi_tier1_vkcts()   sets CROI_TIER1_VKCTS (deqp-vk), CROI_TIER1_VKCTS_RUN (vkcts-run) and
#                        CROI_TIER1_VKCTS_DATA (bootfs entries of the data)

function(croi_tier1_vkcts)
  # The CTS knows amd64 and arm64 as CPUs; rv64's tier 1 has no Vulkan layer.
  if(_machine STREQUAL "aarch64")
    set(_cpu DE_CPU_ARM_64)
  elseif(_machine STREQUAL "x86_64")
    set(_cpu DE_CPU_X86_64)
  else()
    return()
  endif()
  set(_v ${PROJECT_SOURCE_DIR}/.cache/ports/vk-cts)
  set(_o ${_out}/vkcts.dir)
  file(STRINGS ${PROJECT_SOURCE_DIR}/ports/vk-cts/sources.txt _list)
  # What the CTS's build compiled, less its shader tools (patch 0003) and plus what a platform brings: the entry
  # point, the test package's, the platform's and the stand-in for the compilers.
  list(APPEND _list framework/platform/tcuMain.cpp external/vulkancts/modules/vulkan/vktTestPackageEntry.cpp
       framework/platform/vectraos/tcuVectraosPlatform.cpp external/vulkancts/framework/vulkan/vkNoShaderTools.cpp)

  set(_vk ${_v}/external/vulkancts/modules/vulkan)
  set(_includes -I${PROJECT_SOURCE_DIR}/ports/vk-cts/compat/include -I${PROJECT_SOURCE_DIR}/.cache/ports/vk-cts-generated)
  foreach(_i framework/common framework/qphelper framework/opengl framework/opengl/wrapper framework/referencerenderer
             framework/opengl/simplereference framework/randomshaders framework/egl framework/egl/wrapper framework/xexml
             framework/delibs/debase framework/delibs/decpp framework/delibs/depool framework/delibs/dethread
             framework/delibs/deutil framework/delibs/destream
             external/vulkancts/framework/vulkan external/vulkancts/framework/vulkan/generated/vulkan
             external/vulkancts/modules/vulkan external/spirv-headers/src/include external/spirv-tools/src/include
             external/amber external/amber/src/include external/amber/src)
    list(APPEND _includes -I${_v}/${_i})
  endforeach()
  foreach(_d api pipeline memory compute synchronization renderpass util amber shader_object draw image ycbcr wsi
             binding_model dynamic_state shaderexecutor)
    list(APPEND _includes -I${_vk}/${_d})
  endforeach()
  # Platform, CPU and library facts the CTS's CMake passes (delibs' deDefs.h reads them), and what this port's
  # patches ask: the Vulkan package alone (CTS_USES_VULKAN), no shader tools, no release-info script.
  set(_defines -D_XOPEN_SOURCE=700 -DDE_OS=DE_OS_UNIX -DDE_CPU=${_cpu} -DDE_COMPILER=DE_COMPILER_CLANG -DDE_PTR_SIZE=8 -DDE_MINGW=0
      -DDE_ASSERT_FAILURE_CALLBACK -DDE_FENV_ACCESS_ON= -DNDEBUG -DDEQP_SUPPORT_DRM=0
      -DDEQP_TARGET_NAME="VectraOS" -DCTS_USES_VULKAN -DDISABLE_SHADERCACHE_IPC -DDEQP_NO_SHADER_TOOLS
      -DDEQP_USE_RELEASE_INFO_FILE -DAMBER_CTS_VULKAN_HEADER=1)
  set(_amber_defines -D__Fuchsia__ -DAMBER_ENABLE_CLSPV=0 -DAMBER_ENABLE_DXC=0 -DAMBER_ENABLE_LODEPNG=0
      -DAMBER_ENABLE_RTTI=1 -DAMBER_ENABLE_SHADERC=0 -DAMBER_ENABLE_SPIRV_TOOLS=0 -DAMBER_ENGINE_DAWN=0
      -DAMBER_ENGINE_VULKAN=1)
  # Third-party C and C++, compiled as it is: its warnings are its own. -fPIE: it takes vkGetInstanceProcAddr's
  # address, which a shared library gives (through the GOT, as vkmark does).
  set(_cflags --target=${_triple} --sysroot=${_sysroot} -O2 -fPIE -ffunction-sections -fdata-sections -fwrapv
      -fvisibility=hidden -w)
  set(_objects)
  # What a system with no processes, signals, timers or sockets of the CTS's kind leaves out (its executor and its
  # server), and the PNG reader (no libpng here).
  list(FILTER _list EXCLUDE REGEX "(deTimer|deProcess|deSocket|tcuImageIO)\\.(c|cpp)$")
  list(APPEND _list ../../../ports/vk-cts/compat/compat.c)
  foreach(_f ${_list})
    string(REPLACE "/" "_" _b ${_f})
    string(REGEX REPLACE "\\.(cpp|cc|c)$" ".o" _b ${_b})
    set(_extra)
    if(_f MATCHES "\\.c$")
      set(_cc ${_toolchain_bin}/clang)
      set(_std -std=gnu99)
    else()
      set(_cc ${_toolchain_bin}/clang++)
      set(_std -std=gnu++17 -fvisibility-inlines-hidden)
    endif()
    if(_f MATCHES "^external/amber/")
      list(APPEND _extra ${_amber_defines})
    endif()
    add_custom_command(OUTPUT ${_o}/${_b}
      COMMAND ${CMAKE_COMMAND} -E make_directory ${_o}
      COMMAND ${_cc} ${_cflags} ${_std} ${_defines} ${_extra} ${_includes} -MD -MF ${_o}/${_b}.d
              -c ${_v}/${_f} -o ${_o}/${_b}
      DEPFILE ${_o}/${_b}.d
      DEPENDS cxx ${_v}/${_f} ${_sysroot}/usr/lib/libsys.a
      COMMENT "vk-cts: ${_f}" VERBATIM)
    list(APPEND _objects ${_o}/${_b})
  endforeach()
  # The Vulkan layer's registry, linked as vkmark's is. -z stack-size: the CTS's own threads are few, but its test
  # code puts large objects on the stack.
  add_custom_command(OUTPUT ${_out}/deqp-vk
    COMMAND ${_toolchain_bin}/swift-autolink-extract ${_lib}/libFDIO.a -o ${_o}/autolink
    COMMAND ${VX} library-note ${_o}/libraries.c ${_lib}/libVulkanCoreRegistry.so ${_core_so} ${_t1_so} ${_shared_libs}
    COMMAND ${_toolchain_bin}/clang --target=${_triple} -c ${_o}/libraries.c -o ${_o}/libraries.o
    COMMAND ${_toolchain_bin}/ld.lld --build-id=sha1 -z max-page-size=0x1000 -z noexecstack -z now --eh-frame-hdr
            --no-dynamic-linker -e _start --image-base=0x1000000 -z separate-loadable-segments -z stack-size=8388608
            --gc-sections --no-as-needed ${_lib}/libVulkanCoreRegistry.so --as-needed
            ${_static}/swiftrt.o ${_objects} ${_o}/libraries.o ${_lib}/libFDIO.a ${_core_so} ${_t1_so}
            -L${_shared} @${_o}/autolink -L${_builtins_dir} -L${_sysroot}/usr/lib
            -lc++ -lc++abi -lunwind --start-group -lsys -lc -lm --end-group -lclang_rt.builtins -o ${_out}/deqp-vk
    DEPENDS ${_objects} swift-shared vx ${_shared_libs} ${_t1_so} ${_core_so} ${_lib}/libFDIO.a
            ${_sysroot}/usr/lib/libsys.a
    COMMENT "deqp-vk, C++ linked with FDIO, the Vulkan layer and the shared Swift runtime")
  # vkcts-run: a C program, which starts deqp-vk on batches of cases.
  croi_tier1_c(vkcts-run SOURCES ${PROJECT_SOURCE_DIR}/ports/vk-cts/run.c)
  add_custom_target(vk-cts ALL DEPENDS ${_out}/deqp-vk ${_out}/vkcts-run)
  set_property(GLOBAL PROPERTY CROI_TIER1_VKCTS ${_out}/deqp-vk)
  set_property(GLOBAL PROPERTY CROI_TIER1_VKCTS_RUN ${_out}/vkcts-run)

  # Its data: the SPIR-V ports/vk-cts/programs.sh made, where --deqp-archive-dir=/lib/vk-cts finds it
  # (vulkan/prebuilt); made by the host, not by this build, so an image without it has the program and no shaders.
  # The cases' lists (ports/vk-cts/cases.sh) are written here, for the images that run them.
  set(_programs ${PROJECT_SOURCE_DIR}/.cache/ports/vk-cts-programs)
  set(_data_entries)
  if(EXISTS ${_programs}/index.bin)
    file(GLOB _spv RELATIVE ${_programs} ${_programs}/*)
    foreach(_d ${_spv})
      list(APPEND _data_entries lib/vk-cts/vulkan/prebuilt/${_d}=${_programs}/${_d})
    endforeach()
  endif()
  # The Amber scripts the subset's cases read (vulkan/amber), from the CTS's own data.
  set(_amber ${PROJECT_SOURCE_DIR}/.cache/ports/vk-cts/external/vulkancts/data/vulkan/amber)
  foreach(_g api compute memory pipeline renderpass synchronization)
    file(GLOB_RECURSE _scripts RELATIVE ${_amber} ${_amber}/${_g}/*.amber)
    foreach(_s ${_scripts})
      list(APPEND _data_entries lib/vk-cts/vulkan/amber/${_s}=${_amber}/${_s})
    endforeach()
  endforeach()
  execute_process(COMMAND bash ${PROJECT_SOURCE_DIR}/ports/vk-cts/cases.sh ${CMAKE_BINARY_DIR}/vk-cts-cases OUTPUT_QUIET)
  set_property(GLOBAL PROPERTY CROI_TIER1_VKCTS_DATA ${_data_entries})
endfunction()
