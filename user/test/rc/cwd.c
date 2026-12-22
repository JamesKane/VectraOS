// SPDX-License-Identifier: BSD-3-Clause

// bin/t-cwd: prints the directory it was started in. In C because it is what
// a C program without fdio sees: the libc's own getcwd.

#include <stdio.h>
#include <unistd.h>

int main(void) {
  char directory[256];
  if (!getcwd(directory, sizeof directory)) return 1;
  puts(directory);
  // One byte short of it.
  size_t length = 0;
  while (directory[length]) length++;
  return getcwd(directory, length) ? 2 : 0;
}
