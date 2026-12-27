// The app's processor time by the kind of core, and how fast those run. iOS slows them down, or keeps the app off them,
// when the device gets hot or the GPU needs the power, which the load that Load.swift measures doesn't show.
#include "cputime.h"
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <mach/task_inspect.h>

int cpu_time(CPUTime *t) {
  task_power_info_v2_data_t p = {0};
  mach_msg_type_number_t n = TASK_POWER_INFO_V2_COUNT;
  kern_return_t kr = task_info(mach_task_self(), TASK_POWER_INFO_V2, (task_info_t)&p, &n);
  if (kr != KERN_SUCCESS) return kr;
  struct task_inspect_basic_counts c = {0};
  n = TASK_INSPECT_BASIC_COUNTS_COUNT;
  task_inspect(mach_task_self(), TASK_INSPECT_BASIC_COUNTS, (task_inspect_info_t)&c, &n);
  mach_timebase_info_data_t base;
  mach_timebase_info(&base);
  double seconds = base.numer / (base.denom * 1e9);
  *t = (CPUTime){(p.cpu_energy.total_user + p.cpu_energy.total_system) * seconds, p.task_ptime * seconds, c.cycles};
  return 0;
}
