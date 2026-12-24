# What the everyday image holds beside run.cmake's desktop: the shortcuts and the tiling layout, windows to look at, and the fonts' licences.
# Adds to _everyday, whose files the image depends on; included by everyday.cmake.
list(APPEND _everyday bin/chords=${_programs}/chords etc/manifests/chords.manifest=${_repo}/shell/chords/chords.manifest
     bin/master-stack=${_programs}/master-stack etc/manifests/master-stack.manifest=${_repo}/shell/layouts/master-stack/master-stack.manifest)
foreach(_a minimal gpuwindow)
  list(APPEND _everyday bin/${_a}=${_programs}/${_a} etc/manifests/${_a}.manifest=${CMAKE_CURRENT_LIST_DIR}/manifests/${_a})
endforeach()
file(GLOB _licences CONFIGURE_DEPENDS ${_repo}/data/fonts/*/OFL.txt ${_repo}/data/fonts/*/LICENSE.md)
foreach(_l ${_licences})
  file(RELATIVE_PATH _name ${_repo}/data ${_l})
  list(APPEND _everyday lib/${_name}=${_l})
endforeach()

# Checks and loads to start by name (`start NAME`): the manifests say `test`, so Deskbar's menu leaves them out.
croi_user_program(${_programs}/twenty PIE SYS IPC SWIFT ${_repo}/shell/layouts/tests/board/Main.swift)
croi_user_program(${_programs}/compose-cpu PIE SYS IPC UNMARKED SWIFT ${_repo}/services/radharc/tests/cpu/Main.swift ${_report})
list(APPEND _everyday bin/twenty=${_programs}/twenty etc/manifests/twenty.manifest=${_repo}/shell/layouts/tests/board/twenty.manifest
     bin/compose-cpu=${_programs}/compose-cpu etc/manifests/compose-cpu.manifest=${_repo}/services/radharc/tests/cpu/compose-cpu.manifest
     bin/loinnir-test=${_programs}/loinnir-test etc/manifests/loinnir-test.manifest=${_manifests}/loinnir-test-board)

# Tier 1's (tier1.cmake), where the tree is configured with it: glmark2 (glmark2(8)) and vkmark (vkmark(8)) in Deskbar's menu, for the ports whose
# sources are in .cache/ports, their data, and the libraries they are bound to (tier1.cmake's _mark_libs).
set(_everyday_apps)  # their names, apart by spaces, for the test
if(ATHANOR_TIER1)
  list(APPEND _everyday ${_mark_libs})
  foreach(_a glmark2 vkmark)
    string(TOUPPER ${_a} _upper)
    get_property(_program GLOBAL PROPERTY CROI_TIER1_${_upper})
    get_property(_data GLOBAL PROPERTY CROI_TIER1_${_upper}_DATA)
    if(_program)
      get_filename_component(_name ${_program} NAME)
      list(APPEND _everyday bin/${_name}=${_program} etc/manifests/${_a}.manifest=${_repo}/ports/${_a}/${_a}.manifest ${_data})
      string(APPEND _everyday_apps " ${_a}")
    else()
      message(NOTICE "** the everyday image has no ${_a}: its source isn't in .cache/ports (ports/${_a}/README.md)")
    endif()
  endforeach()
  # Checks to start by name: gl-test, vulkan-test and vulkan-present draw on the GPU, and compose-test starts the last and judges the desktop. From
  # a terminal, by their own names: full Swift's and Foundation's.
  list(APPEND _everyday bin/gl-test=${_t1}/gl-test etc/manifests/gl-test.manifest=${_repo}/user/tier1/gl-test-board.manifest
       bin/vulkan-test=${_t1}/vulkan-test-core etc/manifests/vulkan-test.manifest=${_repo}/user/tier1/vulkan-test-board.manifest
       bin/vulkan-present=${_t1}/vulkan-present etc/manifests/vulkan-present.manifest=${_repo}/user/tier1/vulkan-present-board.manifest
       bin/compose-test=${_programs}/compose-test etc/manifests/compose-test.manifest=${_repo}/services/radharc/tests/gpu/compose-test-desktop.manifest)
  foreach(_p swift-hello swift-async foundation-test)
    list(APPEND _everyday bin/${_p}=${_t1}/${_p})
  endforeach()
  list(REMOVE_DUPLICATES _everyday)
endif()
