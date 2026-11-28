# The kernel panic record's format (D191): written by the kernel into the
# loader's reserved crash-log region, read by the next boot's kernel and by
# crashd. It allocates nothing.
add_library(croi-crashlog STATIC CrashLog/CrashLog.swift)
set_target_properties(croi-crashlog PROPERTIES Swift_MODULE_NAME CrashLog)
