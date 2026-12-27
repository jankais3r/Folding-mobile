# Running the GPU cores

Folding@home's GPU cores 27 and 28 are OpenMM on OpenCL (or CUDA and HIP). They exist for Windows and Linux on x86-64 only.
An iPhone has an ARM processor, no Windows, no OpenCL, and a GPU without double precision. This page describes how the
unchanged `FahCore_28.exe` runs there all the same. [gpu/README.md](../gpu/README.md) lists the changes to the projects that
are used for it.

```
 FahCore_28.exe, OpenMM.dll, OpenMMOpenCL.dll        x86-64 code for Windows, unchanged
        │  FEX translates it to ARM while it runs
        ▼
 kernel32.dll, ntdll.dll, ucrtbase.dll, …            Wine's Windows libraries, ARM code (ARM64EC)
 opencl.dll → metalcl.dll                            MetalCL's Windows side
        │  Wine's "unix calls" lead out of Windows
        ▼
 libfahwine.dylib                                    Wine's native side, its server, the launcher
 MetalCL.framework, MetalCLCompiler.framework        OpenCL 3 on Metal, with Clang as its compiler
        ▼
 Metal, the GPU
```

All of this is one process: the app. It is only in builds with `GPU_WINE=1`. At its start the app looks for these parts in its
own folder (`GPUFolding.supported`). Without them the GPU's controls are disabled and say that GPU support was not compiled
in, and the app neither requests nor starts GPU units.

| Part | From | In the app |
| --- | --- | --- |
| The cores, without their CUDA and HIP libraries | Folding@home's servers, at build time | `gpucores/core28-8.3.1/`, `gpucores.json` |
| Wine 11.4 and FEX, as adapted to iOS by [Madeira](https://github.com/willfaust/Madeira) | `gpu/wine/build_windows.sh`: builds the native side, and takes the Windows libraries, FEX among them, ready-made from Madeira's repository | `Frameworks/libfahwine.dylib`, `arm64ec-windows/`, `nls/`, `prefix-template.tar.gz` |
| [MetalCL](https://github.com/metalsharp/MetalCL) 1.4.0 with changes | built by `gpu/build_gpu.sh` | the two frameworks, `opencl.dll`, `metalcl.dll` |
| The launcher | `gpu/wine/fahwine.m` | in `libfahwine.dylib` |

## Executable memory

FEX writes ARM code while the core runs. iOS executes only code that was signed with an app, with one exception: memory
that a debugger has prepared. [StikDebug](https://github.com/StikDebug/StikDebug) is a debugger that runs on the device
itself. iOS lets it attach only to apps with a development signature (`get-task-allow`).

1. `Windows.attach` opens StikDebug with a link that contains the app's process ID and a script (`jit.js`, from Madeira).
   StikDebug attaches and runs the script.
2. `fw_make_pool` executes the instruction `brk #0xf00d`, with a command and a size in registers. The app stops there, the
   script sees the stop, provides 256 MB of executable memory, and lets the app go on.
3. The launcher maps the same memory a second time, writable. FEX writes at one address and executes at the other. The code
   of Wine's Windows libraries is copied there too, because iOS wouldn't execute it from their files.
4. A second `brk` tells the script to detach. The debugger isn't needed any more, and every signal inside Wine would be
   slower with it.

If iOS doesn't open StikDebug's link, the user can start the app from StikDebug's list instead. The app shows how.

## Starting Wine without starting a program

Normally Wine is several processes: a server, and one for each Windows program. Here they are threads.

`Windows.run` does the following for each unit:

1. **Check the GPU's doubles**, see [below](#double-precision).
2. **Make `C:\fah`.** It holds links to the core's files in the app and to the unit's folder. The core therefore works in
   the unit's own folder, as on a PC.
3. **Prepare the executable memory**, as described above.
4. **`fw_run`** (`gpu/wine/fahwine.m`):
   - unpacks Wine's folder with the registry on the first start, and links the Windows libraries into `system32`,
   - tells FEX which instructions this processor has. FEX can't find out by itself on iOS, and wrong guesses would give
     wrong numbers.
   - starts Wine's server on a thread and connects to it through a pair of sockets,
   - calls Wine's `main` on another thread with
     `C:\fah\core28-8.3.1\FahCore_28.exe -dir <unit> -suffix 01 -version 8.5.6 -checkpoint 5 -opencl-platform 0 -opencl-device 0 -gpu 0`.
   - When the program ends, Wine jumps back to that call instead of ending the process. The exit code goes to the app.

Wine can't be taken down again within a process. So each start of the app can run one GPU unit. The app requests the next
one after it has been closed and opened again.

### Two programs, one process

A CPU core may run at the same time, and it uses the process's current folder and standard output. Wine changes folders all
the time and writes messages. `gpu/wine/apart.c` gives Wine functions of its own for that: a current folder for each
thread, and the log file `wine.log` instead of standard error. These replace the system's functions only inside
`libfahwine.dylib`. `documented.c` does the same for functions of iOS that Apple doesn't document, and `stubs.c` for the
parts of Wine that a program without windows doesn't need.

## OpenCL on Metal

OpenMM contains its computations as OpenCL source text, and has it compiled for the GPU it finds.

- A call such as `clEnqueueNDRangeKernel` goes from `opencl.dll` to `metalcl.dll`, and through Wine into MetalCL. There it
  becomes a Metal command.
- `clBuildProgram` starts Clang inside the app. It turns the source into LLVM's intermediate code, MetalCL adapts that to
  the form which Metal's own compiler uses, and Metal makes the GPU's code from it. This needs no executable memory: it is
  code for the GPU.
- MetalCL doesn't offer OpenCL's 64-bit atomics here (`METALCL_HIDE_EXTENSIONS`). It would have to make them with locks,
  and OpenMM is faster with two 32-bit additions.

The app requests its GPU units as a PC with an Intel Arc Pro B50 ([network](network.md#what-the-app-says-about-itself)). The
core itself uses the first OpenCL device it finds, which is MetalCL's. It is started without `-gpu-vendor`, since it would look
for a driver of that vendor otherwise.

## Double precision

OpenMM calculates forces in single precision, and sums and integrates with doubles ("mixed" precision). Apple's GPUs have
none. MetalCL replaces each operation on doubles by a function that calculates with integers
(`src/core/kernellib/softfloat.cl`) and gives the result that the IEEE 754 standard demands, to the last bit. The functions
were rewritten for this project, which made the kernels with most doubles 2.5 to 3 times faster.

A wrong bit there would be a wrong result that nobody notices. So before each unit the app compares 200 million results of
the GPU with the processor's, which has doubles in hardware (`gpu/doubles.cpp`): sums, differences, products, quotients,
square roots, multiply-adds and conversions. Many of the operands are chosen to be difficult: results half way between two
doubles, sums that cancel, the largest and smallest numbers. If one bit differs, nothing is started.

This checks the arithmetic, not the whole calculation. For that there is the [comparison with a PC](verification.md).

## Pausing and slowing down

A GPU core saves its work only every few percent, and Wine can't be started twice. So the app never stops a GPU core.
It calls `mcl_set_limit` in MetalCL instead, which sets the share of the time that the GPU may work. With 0, MetalCL keeps
what the core sends, and the core waits as if the GPU were very slow. The app does this when the user pauses, off the
charger, when the device is hot, and in the background if iOS doesn't allow GPU work there.

If the app is closed, the unit goes on from the core's last checkpoint the next time.

If iOS refuses a piece of work, MetalCL lets everything after it fail too, until the core has started over from its
checkpoint. Otherwise the core could go on with half a step.

## Progress

The core reports a step only every percent. MetalCL counts the runs of OpenMM's integrator kernels (`mcl_steps`), and the
app adds those to the last reported step.

## Speed

On an iPhone 17 Pro, a unit of project 15510 (51,928 atoms) folds at about 19 ns/day. The GPU is busy 98% of the time then,
so the translation of the x86-64 code costs little: nearly all the work is the GPU's.

## Logs

Settings > Logs shows them, and they are in `Documents/logs`: `wine.log`, `metalcl.log` (failed builds and commands, and the
GPU's time for each kernel), `core.log` and `core-science.log`.
