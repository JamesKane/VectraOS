# The loader's boot entry (D187): a request file read, an EFI_LOAD_OPTION
# and a BootOrder edited in byte buffers. It allocates nothing, for the
# loader, which has no heap.
add_library(croi-bootentry STATIC BootEntry/BootEntry.swift)
set_target_properties(croi-bootentry PROPERTIES Swift_MODULE_NAME BootEntry)
