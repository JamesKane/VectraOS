// SPDX-License-Identifier: BSD-3-Clause

// getrusage (<sys/resource.h>): zeros for children (no process has any
// that it waited for here), and ENOSYS for the process and the thread, as
// the kernel doesn't say what CPU time they have had. In C because it
// fills a struct rusage.

#include <errno.h>
#include <string.h>
#include <sys/resource.h>

int getrusage(int who, struct rusage *usage) {
  switch (who) {
  case RUSAGE_CHILDREN: memset(usage, 0, sizeof *usage); return 0;
  case RUSAGE_SELF:
  case RUSAGE_THREAD: errno = ENOSYS; return -1;
  default: errno = EINVAL; return -1;
  }
}
