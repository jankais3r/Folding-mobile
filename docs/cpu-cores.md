# Running the CPU cores

A Folding@home core is a program of its own. The desktop client starts it with a few arguments, watches its files, and
sends it a signal when it has to stop. The CPU cores a8 and a9 exist for Macs with Apple silicon, so their code runs on an
iPhone's processor as it is. What is missing is everything around it: iOS starts no programs for an app, and a macOS
program expects libraries, functions and freedoms that iOS doesn't have.

So the build converts each core into a library, and the app calls its `main()`. A second library, the *shim*, makes the core
believe that it is alone in a process.

```
 FoldingMobile (the app)
   │  dlopen("Frameworks/fahshim.framework/fahshim"), then fahshim_run(core, main, folder, arguments)
   ▼
 fahshim ── passes on everything else to ──▶ libSystem, Security, IOKit
   │  dlopen("Frameworks/libFahCore_a8.dylib"), then main(argc, argv)
   ▼
 libFahCore_a8.dylib   takes libSystem and others from "@loader_path/fahshim.framework/fahshim"
```

## At build time

### Download: `tools/fetch_cores.py`

`cores.manifest.json` lists the address, version and SHA-256 of each core's official package. The script downloads it, and
also tries the next version numbers, because the servers have no list of files. The newest package wins.
`CORES_STRICT=1` accepts only the listed versions.

The SHA-256 matters beyond the download. An assignment names the package that its unit has to be calculated with, so
`tools/collect_cores.py` writes address and checksum into `cores.json`, which the app compares with each assignment.

### Conversion: `tools/core2dylib.py`

The script changes the Mach-O file's structure. The core's machine code stays the same, except for one instruction (see
[the current step](#the-current-step)).

| Change | Why |
| --- | --- |
| The file type becomes `MH_DYLIB`, with a name (`LC_ID_DYLIB`). `LC_MAIN` and `LC_LOAD_DYLINKER` go. | `dlopen` loads only libraries. The place of `main()`, which `LC_MAIN` held, goes into `cores.json` as `entry`. |
| The segment `__PAGEZERO` goes. | A library can't have one. The tables for rebasing and binding name segments by number, so all numbers in them go down by one. |
| libSystem, CoreServices, Security and IOKit become `@loader_path/fahshim.framework/fahshim`. | The core's calls go to the shim first. |
| `/Versions/A/` disappears from the paths of other frameworks. | iOS has no such folders. |
| The platform becomes iOS. | dyld refuses a library that was built for macOS. |
| The sections with static initializers become ordinary data. | dyld would run them once, when it loads the library. The shim runs them before each run instead. |
| The flags for shared C++ symbols go. | dyld would join symbols of the same name from two cores, and a8 would use objects of a9. |
| The signature goes. | It doesn't fit any more. The build signs the library again. |

`tools/loads.py` then checks every binary in the app against the rules by which dyld refuses files.

## At run time

### The shim: `shim/fahshim.c`

The shim exports a function of the same name for each call that has to work differently, and re-exports libSystem, Security
and IOKit for all others. Only the cores are linked with it, so the rest of the app keeps the system's functions.

| The core calls | It gets |
| --- | --- |
| `exit`, `abort` | A jump back into `fahshim_run` (`siglongjmp`). The app would end otherwise. |
| `atexit`, `__cxa_atexit` | A list for this run. The shim calls these functions when the core ends, as the system does for a program. |
| `signal`, `sigaction`, `kill`, `raise` | The handler is only recorded. To stop the core, the app has the shim call the one for `SIGINT`. |
| `pthread_create` | The thread, and an entry in a list, which pausing and the CPU limit work with |
| `sched_yield`, `_NSGetEnviron` | Other values next to a GPU unit (see [below](#next-to-a-gpu-unit)) |
| `fopen`, `fclose` | `md.log` is written line by line, so that the app sees progress. Standard output stays open. |
| `nice`, `setpriority` | Nothing happens: this would slow down the whole app. |
| `fork`, `execv`, `popen` | An error and a line in the log |
| `Gestalt`, `SecTrustCopyAnchorCertificates`, `IOPM…`, `IOPS…` | Simple answers. iOS doesn't have or doesn't document these. |

### Starting

`CoreBridge.start` creates a thread with a stack of 16 MB and calls

```
fahshim_run("…/Frameworks/libFahCore_a8.dylib", entry, "…/FAHClient/work",
            FahCore_a8 -dir <unit> -suffix 01 -version 8.5.6 -lifeline <pid> -np <threads>)
```

These are the arguments that the desktop client gives. The shim then

1. loads the core with `dlopen` and looks up its header in memory,
2. saves a copy of its writable segments (first run), or puts that copy back (later runs),
3. changes to the folder with the units and keeps the app's standard output and error aside, because the core redirects
   both into its log,
4. sets the point that `exit` jumps back to,
5. runs the static initializers and then `main()`, both in the order that dyld would,
6. runs the core's exit handlers, which also ends its OpenMP threads, puts standard output back, and returns the exit code.

### Running again

dyld never unloads the cores, because they use thread-local variables. A second `main()` in the same memory would find the
globals of the first run. That is why the shim restores the writable segments and repeats the static initializers before
each run. So the app can run any number of units, with either core, without being restarted. Only one CPU core runs at a
time.

### Stopping, pausing, slowing down

- **Stop:** the shim calls the core's own handler for `SIGINT`. The core writes a checkpoint and exits with 102, as after
  Ctrl+C on a computer. The next run goes on from there.
- **Pause:** all threads of the core are suspended (`thread_suspend`) and later resumed. Nothing is saved or started again,
  so this works at any time and costs nothing.
- **CPU utilization:** in every 200 ms, the threads run for the chosen share and are suspended for the rest. This cools all
  processor cores evenly, and all threads of the core stop at the same time, so none waits for another.

The thread that does this allocates no memory and writes no log while the others are suspended: one of them could hold the
lock for that.

### Precise progress reporting

The core writes its progress every whole percent point, which can take many minutes. But GROMACS calls a function of the core after
each step (`fcReportProgress`). The conversion replaces that function's first instruction with a jump to four instructions
in the unused space before the code. They store the step in four unused bytes of the core's data, run the instruction that
was replaced, and jump back. A mark (`FAHSTEP1`) tells the shim where these bytes are, and `fahshim_step()` returns them.

If the function isn't there or begins in another way, the conversion leaves it alone, and the app shows a coarser
progress.

### Next to a GPU unit

Two things change when the core shares the device with a GPU unit. Both were measured on an iPhone 17 Pro, and
[folding.md](folding.md#processor-cores) says more about the threads.

- While the GPU works, iOS keeps the app's threads off the fastest processor cores, unless they have a fixed priority. So
  the core's threads get one (`SCHED_RR`, priority 47).
- OpenMP's threads wait for each other by spinning and calling `sched_yield`. On processors that others want too, each such
  call can cost 10 ms. So the shim answers `sched_yield` without doing anything, and tells OpenMP to let threads sleep after
  1 ms (`KMP_BLOCKTIME=1`).

## Limitations

- A core that crashes takes the app with it. The desktop client only sees a dead process and starts it again.
- A core that is newer than the ones in the app can't be downloaded: iOS runs only code that was signed with the app. The
  app has to be built again to include the new core. Until then, work units based on the new core are returned back to the server.
