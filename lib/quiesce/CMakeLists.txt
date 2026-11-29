# The panic quiesce list's format and checks (D196): the writes and polls
# that stop each device, registered by devmgr ahead of time and replayed by
# the kernel's panic before a warm boot. It allocates nothing.
add_library(croi-quiesce STATIC Quiesce/Quiesce.swift)
set_target_properties(croi-quiesce PROPERTIES Swift_MODULE_NAME Quiesce)
