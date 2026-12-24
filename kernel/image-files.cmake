# The files a bootfs image is made of, out of its entries (NAME=FILE): what it depends on. An image whose rule says them by hand is made too early in a
# clean build, or not made again after a change, where the hand forgot one.
#   athanor_image_files(OUT ENTRIES...)
function(athanor_image_files out)
  set(files ${ARGN})
  list(TRANSFORM files REPLACE "^[^=]*=" "")
  list(REMOVE_DUPLICATES files)
  set(${out} ${files} PARENT_SCOPE)
endfunction()
