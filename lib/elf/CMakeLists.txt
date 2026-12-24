# ELF images, for the loader (the kernel); programs compile the source in
# (user/lib/loader, system/ld).
add_library(croi-elf STATIC Elf/ElfImage.swift)
set_target_properties(croi-elf PROPERTIES Swift_MODULE_NAME Elf)
