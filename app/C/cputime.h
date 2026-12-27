#pragma once

/// What this app has used of the device's processors so far
typedef struct {
  double time, fast_time;   // seconds, of all of them and of the performance cores alone
  double cycles;            // clock cycles of all of them, 0 if iOS doesn't tell
} CPUTime;

/// 0, or an error if iOS doesn't tell
int cpu_time(CPUTime *t);
