# What the everyday image holds beside run.cmake's desktop: the shortcuts and the tiling layout, windows to look at, and the fonts' licences.
# Adds to _everyday and _everyday_files; included by everyday.cmake.
list(APPEND _everyday bin/chords=${_programs}/chords etc/manifests/chords.manifest=${_repo}/shell/chords/chords.manifest
     bin/master-stack=${_programs}/master-stack etc/manifests/master-stack.manifest=${_repo}/shell/layouts/master-stack/master-stack.manifest)
list(APPEND _everyday_files ${_programs}/chords ${_repo}/shell/chords/chords.manifest
     ${_programs}/master-stack ${_repo}/shell/layouts/master-stack/master-stack.manifest)
foreach(_a minimal gpuwindow)
  list(APPEND _everyday bin/${_a}=${_programs}/${_a} etc/manifests/${_a}.manifest=${CMAKE_CURRENT_LIST_DIR}/manifests/${_a})
  list(APPEND _everyday_files ${_programs}/${_a} ${CMAKE_CURRENT_LIST_DIR}/manifests/${_a})
endforeach()
file(GLOB _licences CONFIGURE_DEPENDS ${_repo}/data/fonts/*/OFL.txt ${_repo}/data/fonts/*/LICENSE.md)
foreach(_l ${_licences})
  file(RELATIVE_PATH _name ${_repo}/data ${_l})
  list(APPEND _everyday lib/${_name}=${_l})
endforeach()
