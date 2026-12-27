// usage PID   prints the peak memory in bytes and the CPU instructions of one
// process, as the macOS kernel counts them.
#include <libproc.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/resource.h>

int main(int argc, char **argv) {
  struct rusage_info_v6 use;
  int pid = argc == 2 ? atoi(argv[1]) : 0;
  if (pid <= 0 || proc_pid_rusage(pid, RUSAGE_INFO_V6, (rusage_info_t *)&use)) return 1;
  printf("%llu %llu\n", use.ri_lifetime_max_phys_footprint, use.ri_instructions);
  return 0;
}
