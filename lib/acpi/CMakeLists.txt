# The ACPI root (RSDP, XSDT and the checksums) and the IORT walk, shared by the loader (the
# console's tables, the ITS DeviceIDs) and the kernel (all of them). It allocates nothing.
add_library(croi-acpi STATIC AcpiRoot/AcpiRoot.swift AcpiRoot/Iort.swift)
set_target_properties(croi-acpi PROPERTIES Swift_MODULE_NAME AcpiRoot)
