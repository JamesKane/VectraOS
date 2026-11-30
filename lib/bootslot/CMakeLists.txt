# The ESP's slot record (D204): the loader's choice of which copy of the system
# starts, in byte buffers. It allocates nothing, for the loader, which has no heap.
add_library(croi-bootslot STATIC BootSlot/BootSlot.swift)
set_target_properties(croi-bootslot PROPERTIES Swift_MODULE_NAME BootSlot)
