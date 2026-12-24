# The memory ranges the loader leaves the kernel, and its own records (header only).
add_library(croi-handoff INTERFACE)
target_include_directories(croi-handoff INTERFACE include)
