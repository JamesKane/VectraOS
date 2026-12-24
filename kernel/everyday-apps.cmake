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

# Tier 1's (tier1.cmake), where the tree is configured with it: glmark2 (glmark2(8)) and vkmark (vkmark(8)) in Deskbar's menu, for the ports whose
# sources are in .cache/ports, their data, and the shared libraries they are bound to: the Swift runtime's and the GPU's.
set(_everyday_apps)  # their names, apart by spaces, for the test
if(ATHANOR_TIER1)
  get_property(_gpu_libs GLOBAL PROPERTY CROI_TIER1_SHARED)
  list(FILTER _gpu_libs EXCLUDE REGEX "^lib/lib(Kit.*|.*App|Rc|Commands|Guide.*|Terminal.*|Tracker|Notices)\\.so=")
  foreach(_n _FoundationCShims _FoundationCollections FoundationEssentials)
    list(APPEND _swift_libs ${_t1}/shared/lib${_n}.so)
  endforeach()
  athanor_tier1_libraries(_everyday ${_swift_libs})
  list(APPEND _everyday ${_gpu_libs})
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
  list(REMOVE_DUPLICATES _everyday)
endif()
