# Fails if a linked Embedded Swift program or library holds the text that a value without a description becomes.
#
#   cmake -DIMAGE=<program> -P CheckNoPlaceholder.cmake
#
# In Embedded Swift "\(x)" of an enum, struct, array or optional that isn't CustomStringConvertible, or of an `any Error`, is
# always "(cannot print value in embedded Swift)", without a warning: a message that says nothing, and in a comparison every
# two values the same.

file(STRINGS ${IMAGE} found REGEX "cannot print value in embedded Swift" LIMIT_COUNT 1)
if(found)
  message(FATAL_ERROR "${IMAGE} puts a value with no description of its own into a String: Embedded Swift prints none. "
    "Print its rawValue or a text of its own, and catch errors by type (do throws(E)).")
endif()
