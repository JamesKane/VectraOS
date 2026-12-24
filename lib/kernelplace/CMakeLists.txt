# Where the loader puts the kernel: a rule over the firmware's free ranges. It allocates nothing, for the loader, which has no heap.
add_library(croi-kernelplace STATIC KernelPlace/KernelPlace.swift)
set_target_properties(croi-kernelplace PROPERTIES Swift_MODULE_NAME KernelPlace)
