# GPU folding

The GPU cores (27, 28) are OpenMM on OpenCL, and exist for Windows and Linux on x86-64 only. iOS has neither
OpenCL nor x86. This folder holds the parts that bring them together:

| Part | What it does | State |
| --- | --- | --- |
| [MetalCL](https://github.com/metalsharp/MetalCL) 1.4.0, with `patches/` | OpenCL on Metal, compiled on the device | runs on an iPhone 17 Pro |
| `doubles.cpp`, `CMakeLists.txt` | `libfahdoubles.dylib`: compares the GPU's software doubles with the processor's before each unit | runs on an iPhone 17 Pro |
| `wine/`: Wine 11.4 and FEX from [Madeira](https://github.com/willfaust/Madeira), with `patches/` | Runs the real Windows cores in the app, with MetalCL as their `OpenCL.dll` | runs on an iPhone 17 Pro: `FahCore_28.exe` folds a real unit (project 15510, 51,928 atoms) at 19 ns/day |

```sh
gpu/build_gpu.sh              # once: an hour or more, 12 GB in build/gpu
gpu/wine/build_windows.sh     # once, after build_gpu.sh: needs bison 3 and flex
GPU_WINE=1 ./build_ios.sh     # the app that folds GPU units; downloads cores 28 and 27 from Folding@home
```

## Folding GPU units

An app built with `GPU_WINE=1` folds GPU units on its Fold page, alone or next to a CPU unit. Everything runs in the
app's own process: Wine's libraries are ARM64EC and native, and FEX translates only the core's x86-64 code.

The app requests GPU units and returns their results like those of the CPU, if "Automatically request new WUs"
and "Automatically submit completed WUs" are on, or with the buttons on its Work Units page. One launch of the app can run
Wine only once, so it folds one GPU unit and requests the next one after it has been opened from StikDebug again. The
results of a core that gave up are returned as failed.

A complete unit of an iPhone 17 Pro agreed with OpenMM on a PC with an NVIDIA card: the same forces within the accuracy that
single precision has there too, and the same energies, volume and structure within the statistical errors.

A unit that is copied to Documents/FAHClient/work/<name>/wudata_01.dat is folded too. The data itself says which core it is
for. Results of such units stay on the device.

- A GPU unit is paused in place, not stopped: the core saves its work only every few percent, and Wine can't be started
  twice in one launch of the app. MetalCL keeps what the core sends to the GPU (`mcl_set_limit`) while the user pauses,
  the device is hot or off the charger, or the app is not on the screen and iOS refuses the GPU there. If the app is
  closed, the unit goes on from its last checkpoint.
- With "Continue folding while backgrounded" (`app/Sources/Background.swift`) a picture in picture keeps the app running
  when it leaves the screen. Apple documents GPU work there only for devices that offer it to a
  BGContinuedProcessingTask, with the entitlement `com.apple.developer.background-tasks.continued-processing.gpu`
  ("Background GPU Access") in the app's provisioning profile. An iPhone 17 Pro with iOS 27.3 offers no such task, but
  the GPU works all the same while the window is open. The app asks for the task where it can, then tries with a little
  work that nothing depends on, and keeps the unit paused if that is refused. That is done the first time after each start
  of the app; if all of it went through, the unit isn't paused the next times. Settings shows how it went.
- Before each run the app compares 200 million software doubles of the GPU with the processor's, and refuses to fold if
  one bit differs.
- When the device gets hot, the CPU core and the GPU pause together. While the GPU works iOS keeps the app off
  the fastest cores (performance cores, or super cores from the A20 Pro and M5 on), unless its threads have a fixed priority. So the core's threads get one, and there are two fewer
  than the device has cores, for the threads that feed the GPU ("[load]" in the app's log). The core's threads also sleep
  instead of spinning while they wait for each other (`shim/fahshim.c`): on processors that they share with the GPU's
  threads, a CPU unit would stand still otherwise. `wine/apart.c` keeps
  the two apart: Wine changes to other folders and writes to standard error, and the CPU core uses the process's folder
  and hands in its standard output with its results.
- iOS runs generated code only in memory that a debugger has prepared. The app opens StikDebug with Madeira's script
  (`jit.js`), asks it for 256 MB and lets it go. That needs iOS 26, StikDebug set up on the device, and an app signed
  with a development certificate (`get-task-allow`). Where iOS finds no app for StikDebug's link, assign `universal.js`
  to Folding@mobile in StikDebug's app list and start the app from there: it stays attached, and Start uses that.
- `wine/fahwine.m` is the launcher, `wine/stubs.c` stands in for the parts of Wine that a console program doesn't use
  (Direct3D, video, TLS), and `wine/pick_libraries.py` takes the libraries that the cores import.
- Logs are in Documents/logs: wine.log, metalcl.log, and the core's own (core.log, core-science.log).
  Settings > Logs shows them too.
- The core is started without `-gpu-vendor`: with it, it wants an OpenCL platform of that vendor's name.

Madeira is GPL-3.0-or-later, Wine and MetalCL are LGPL. An app built with `GPU_WINE=1` falls under the GPL as a whole
([docs/licenses.md](../docs/licenses.md)).

## Checking a finished unit

The app returns the results of a core only after a complete unit of that core has been calculated again on a Windows PC and
the results matched. This applies to each core, version and device model. On the page of such a unit, "Export ZIP for a
Windows PC" packs the unit with `../verify`: `verify.bat` gets Python and the core for Windows, calculates the unit and
says MATCH or NO MATCH. For GPU units it compares

- the steps, the frames and the time of the last state, exactly;
- the forces and the energy of the last state with double precision (OpenMM);
- energies, volume and structure of both runs, within their statistical errors. Two correct runs are never equal to the
  last digit: rounding differs between processors, and the atoms' paths drift apart within a few picoseconds.

## Patches to MetalCL

`patches/metalcl-1.4.0.patch`:

- After a batch has failed on the GPU, everything after it fails too, including `clFinish`, until the program makes a new
  context. Without this the next batches run with what the failed one has left in memory, and a program that checks only the
  result of its waits, as OpenMM does, can go on with wrong numbers. When iOS refuses a batch because the app is in the
  background, MetalCL also stops until the app calls `mcl_set_limit` again. `mcl_refused` counts these batches, and
  `mcl_worked` the seconds that the GPU has worked, `mcl_commands` what it has done, and `mcl_steps` the steps of the
  simulation, which it knows by the names of OpenMM's integrator kernels.
- `METALCL_HIDE_EXTENSIONS` also applies to the macros that kernels test. OpenMM's kernels ask
  `#ifdef cl_khr_int64_base_atomics` themselves, and would use MetalCL's 64-bit atomics otherwise, which take a lock for
  every addition to a force. With the extension hidden they use two 32-bit additions.
- 32-bit `atom_add` is declared where the 64-bit one is hidden. OpenMM then adds a 64-bit one of its own, next to which
  Clang doesn't find the built-in function.
- Integers of sizes that Metal doesn't have are made 32 or 64 bits wide just before the shader is written
  (`src/core/compiler/integers.cc`). LLVM's optimizer turns software doubles into code with 63-bit switches and 128-bit
  products, and Metal's compiler crashes on those.
- Doubles go between functions, and into tables, as their bits (`doublesAsBits` in `fp64.cc`), and vectors of three or
  more go one by one. Functions that freeze values and have vectors of booleans, or of three or more 64-bit integers, are
  split into scalars (`freezesWide`). Metal's compiler crashes or hangs on these.
- `convert_float_rtz`, `_rtp` and `_rtn` of doubles are right where the result is subnormal
  (`vendor/libclc/clc/lib/generic/conversion/clc_convert_float.inc`). GPUs that flush such numbers give the wrong neighbour otherwise.
- `clGetDeviceIDs` takes `CL_DEVICE_TYPE_ALL` with the upper 32 bits set too, as the Windows cores pass it. Without a
  list of devices they crash.
- Software doubles (`src/core/kernellib/softfloat.cl`): the same results to the last bit, with the kernels that use them most
  2.5 to 3 times faster on an iPhone 17 Pro. MetalCL's own divide and take square roots bit by bit. These work with digits of
  18 bits, estimated in single precision; what is left at the end proves the result right, or else it is done bit by bit.
  Addition, multiplication and multiply-add take the ordinary case in fewer steps. All of it was compared with a processor's
  doubles, bit for bit. On an M1 Max, MetalCL 1.4.0 with these doubles and the two fixes above passes 12 Khronos conformance
  suites, `math_brute_force` and `conversions` among them.
- `METALCL_TIMES=1` (`src/core/runtime/times.mm`), which the app sets for a unit, logs the GPU's time for each kernel.
- `mcl_set_limit(percent)` (`src/core/runtime/limit.mm`) sets the share of the time that the GPU works, 0 to stop it.
- `METALCL_LOG=/a/file` logs to that file.
- `METALCL_HIDE_EXTENSIONS` can change between contexts, and older iPhoneOS SDKs (before 18) compile it, with `compat/`.

`patches/madeira.patch` makes Madeira's loader find MetalCL's native half inside the app's library, gives programs the
app's log as their standard output, looks for Wine's socket in the folder of the thread, and leaves out a probe for the
device's power.

The app and all that it links calls only functions of iOS that Apple's headers document. Madeira and Wine also use others:
`wine/documented.c` and `wine/apart.c` stand in for those inside `libfahwine.dylib`, `compat/os_sync.tbd` lets older SDKs
link the documented calls that wait for a change of memory (iOS 17.4), and `shim/fahshim.c` answers the CPU cores.
