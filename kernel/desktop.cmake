# The desktop's programs from their own sources, in the form the system's have (cmake/CroiUser.cmake). Included by both arches' files after
# devices.cmake and before the base bootfs, whose entries and files it adds to: ATHANOR_DESKTOP_ENTRIES and ATHANOR_DESKTOP_FILES.
set(_repo ${PROJECT_SOURCE_DIR})
set(_programs ${CMAKE_BINARY_DIR}/programs)
# Radharc (radharc(4)), which composes on a GPU that renders where there is one, and else on the CPU.
set(_radharc ${_repo}/services/radharc)
croi_user_program(${_programs}/radharc PIE SYS IPC MODULES VulkanDriversNative SWIFT ${_radharc}/Main.swift ${_radharc}/Desk.swift
  ${_radharc}/Display.swift ${_radharc}/Capture.swift ${_radharc}/Faces.swift ${_radharc}/Unlock.swift ${_radharc}/GPUBuild.swift
  ${_repo}/shell/chords/lib/ChordMap.swift
  INCLUDES ${_repo}/graphics/vulkan/c/include ${_repo}/graphics/venus/c/include)
set(ATHANOR_DESKTOP_ENTRIES bin/radharc=${_programs}/radharc)
set(ATHANOR_DESKTOP_FILES ${_programs}/radharc)
# The UI kit (kit(2)) over the SDK, and the shell's apps over it: each app's views in a module of its own, then its program.
croi_user_module(Kit UNMARKED SWIFT ui/kit/lib)
croi_user_module(KitPlatform UNMARKED SWIFT ui/kit/platform)
croi_user_module(AboutApp UNMARKED SWIFT shell/about/app)
croi_user_module(PreferencesApp UNMARKED SWIFT shell/preferences/app)
croi_user_module(InspectorApp UNMARKED SWIFT shell/inspector/app)
croi_user_module(GuideViewer UNMARKED SWIFT shell/guide/lib)
croi_user_module(GuideApp UNMARKED SWIFT shell/guide/app)
croi_user_module(Notices UNMARKED SWIFT shell/notices/lib)
croi_user_module(NoticesApp UNMARKED SWIFT shell/notices/app)
croi_user_module(DeskbarApp UNMARKED SWIFT shell/deskbar/app)
croi_user_module(Tracker UNMARKED SWIFT shell/tracker/lib)
croi_user_module(TrackerApp UNMARKED SWIFT shell/tracker/app)
foreach(_app about preferences inspector guide notices deskbar tracker)
  croi_user_program(${_programs}/${_app} PIE SYS IPC SWIFT ${_repo}/shell/${_app}/Main.swift)
  list(APPEND ATHANOR_DESKTOP_ENTRIES bin/${_app}=${_programs}/${_app})
  list(APPEND ATHANOR_DESKTOP_FILES ${_programs}/${_app})
endforeach()
# The terminal (terminal(1)): text windows running rc.
croi_user_module(TerminalWindows IPC UNMARKED SWIFT shell/terminal/lib)
croi_user_program(${_programs}/terminal PIE SYS IPC UNMARKED SWIFT ${_repo}/shell/terminal/Main.swift)
list(APPEND ATHANOR_DESKTOP_ENTRIES bin/terminal=${_programs}/terminal)
list(APPEND ATHANOR_DESKTOP_FILES ${_programs}/terminal)
# The audio service (audio(4)), which programs play through.
croi_user_program(${_programs}/audio PIE SYS IPC SWIFT ${_repo}/services/audio/Main.swift)
list(APPEND ATHANOR_DESKTOP_ENTRIES bin/audio=${_programs}/audio etc/manifests/audio.manifest=${CMAKE_CURRENT_LIST_DIR}/manifests/audio)
list(APPEND ATHANOR_DESKTOP_FILES ${_programs}/audio)
# vt (vt(1)): an xterm in a terminal window.
croi_user_module(TerminalCore UNMARKED SWIFT shell/vt/core)
croi_user_module(TerminalApp UNMARKED SWIFT shell/vt/app)
croi_user_program(${_programs}/vt PIE SYS IPC UNMARKED SWIFT ${_repo}/shell/vt/Main.swift)
list(APPEND ATHANOR_DESKTOP_ENTRIES bin/vt=${_programs}/vt)
list(APPEND ATHANOR_DESKTOP_FILES ${_programs}/vt)
# The desktop's test (its `apps` mode judges the apps).
file(GLOB _desktop_test CONFIGURE_DEPENDS ${CMAKE_CURRENT_LIST_DIR}/user/programs/desktop-test/*.swift)
croi_user_program(${_programs}/desktop-test PIE SYS IPC UNMARKED SWIFT ${_desktop_test})
list(APPEND ATHANOR_DESKTOP_ENTRIES bin/desktop-test=${_programs}/desktop-test)
list(APPEND ATHANOR_DESKTOP_FILES ${_programs}/desktop-test)
