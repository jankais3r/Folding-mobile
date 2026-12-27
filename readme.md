# Folding@mobile

An unofficial [Folding@home](https://foldingathome.org) client for iPhone and iPad. It
calculates work units with Folding@home's own cores while you sleep: the CPU cores that were made for Apple Silicon Macs, and the GPU cores that were
made for Windows.

This project isn't affiliated with Folding@home or endorsed by it.

## What it does

- **Folds on the CPU** with the cores a8 and a9 (GROMACS), which run natively inside the app.
- **Folds on the GPU** with the cores 27 and 28 (OpenMM), which run through Wine, FEX
  and OpenCL on Metal. GPU folding needs [StikDebug](https://github.com/StikDebug/StikDebug) for JIT.
- **Doublechecks its work** by re-calculating the first Work Unit on a PC to make sure that even untested devices submit correct results.
- **Requests work units and returns the results** under your user name, team and passkey, like the desktop client.
- **Keeps the device cool**: a limit for the CPU and one for the GPU, and a pause when the device gets hot.
- **Shows** the progress, the estimated points, the molecule in 3D, the project's description, and the statistics of
  users and teams.

## State

| | |
| --- | --- |
| Devices | Tested on one iPhone 17 Pro with iOS 27.3. The app supports every iPhone and iPad with iOS 26 or newer. |
| CPU cores | a8 and a9. Core aa isn't supported. |
| GPU cores | 28 and 27, only with a developer certificate and StikDebug for JIT. |
| Distribution | You build and sign the app yourself. See [docs/building.md](docs/building.md) |

The first unit that each core completes on a device has to be calculated again on a Windows PC and give a matching result.
Until then the app won't submit the results to f@h servers. See [docs/verification.md](docs/verification.md). This verification step is built in to make sure that we only submit valid data.

iPhone 17 Pro is able to comfortably finish a CPU or GPU WU overnight.

## Screenshots

<details><summary>Expand</summary>
<p>

<img src="/docs/img/1_cpu_folding.png" width="300"/>
<img src="/docs/img/2_gpu_folding.png" width="300"/>
<img src="/docs/img/3_work_units.png" width="300"/>
<img src="/docs/img/4_work_unit_detail.png" width="300"/>
<img src="/docs/img/5_protein_viewer.png" width="300"/>
<img src="/docs/img/6_leaderboard.png" width="300"/>
<img src="/docs/img/7_settings_resources.png" width="300"/>
<img src="/docs/img/8_settings_cores.png" width="300"/>
<img src="/docs/img/9_background_folding.png" width="300"/>
<img src="/docs/img/10_pc_validation.png" width="300"/>

</p>
</details>


## Building

On a Mac with the Command Line Tools (Swift 6.3 or newer), without Xcode, or on Linux:

```sh
./build_ios.sh                # folds on the CPU: build/FoldingMobile.ipa, signed ad hoc
```

With GPU folding, for which LLVM and Wine are built from source once:

```sh
gpu/build_gpu.sh              # an hour or more, 12 GB
gpu/wine/build_windows.sh
GPU_WINE=1 ./build_ios.sh
```

Then sign the IPA with your own certificate and install it, for example with Sideloadly, AltStore, or [iLoader](https://github.com/nab138/iloader).
All of it is described in [docs/building.md](docs/building.md).

**No Folding@home binaries are in this repository.** The build downloads the cores from Folding@home's servers and checks
their SHA-256. A finished IPA does contain them, so don't distribute it further. The cores have
[a license of their own](https://ftp.riken.jp/Linux/gentoo-portage/licenses/FAH-EULA-2014), which doesn't allow that.

## Using it

1. In Settings, enter your Folding@home user name, team and [passkey](https://apps.foldingathome.org/getpasskey).
2. Put the device on its charger. In Work Units, request a unit, or turn on "Automatically request new WUs" in Settings.
3. Tap Start on the Fold page, and leave the app open. The screen turns black after some minutes and stays on, because
   locking the device would stop the folding.

To fold on the GPU, install and set up StikDebug first. Start then opens it once for each start of the app.

"Continue folding while backgrounded" keeps folding in a picture-in-picture window while you use other apps.

## How it works

iOS doesn't let an app start other programs, and the cores are programs of their own, for other systems. So the app
brings each one into its own process:

```
 CPU unit                                   GPU unit
 FahCore_a8 / a9 (macOS, arm64)             FahCore_27 / 28.exe (Windows, x86-64)
   converted into a library by the build      FEX translates x86-64 to ARM while it runs
 fahshim                                    Wine: Windows' libraries, and its server as a thread
   stands in for what a program of its        opencl.dll
   own would get from macOS                 MetalCL: OpenCL on Metal
 iOS                                        iOS, Metal, the device's GPU
```

| Document | About |
| --- | --- |
| [docs/architecture.md](docs/architecture.md) | the parts of the app, its files, and a unit's way through it |
| [docs/cpu-cores.md](docs/cpu-cores.md) | how the CPU cores are converted, loaded, run, paused and stopped |
| [docs/gpu-cores.md](docs/gpu-cores.md) | how the Windows GPU cores run: executable memory, Wine, FEX, OpenCL on Metal, double precision |
| [docs/network.md](docs/network.md) | how the app talks to Folding@home, and what it says about itself |
| [docs/folding.md](docs/folding.md) | when the app folds: charger, heat, threads, background, screen |
| [docs/verification.md](docs/verification.md) | how a core has to prove that it calculates correctly on a device |
| [docs/building.md](docs/building.md) | the builds, signing, and TestFlight |
| [gpu/README.md](gpu/README.md) | the GPU parts in detail, with every change to MetalCL and Madeira |
| [docs/licenses.md](docs/licenses.md) | the projects that this one builds on, and their licenses |

## License

The app follows [fah-client-bastet](https://github.com/FoldingAtHome/fah-client-bastet), and the launcher in `gpu/wine` is
based on [Madeira](https://github.com/willfaust/Madeira). Both are under the GPL, version 3 or later, so the project as a whole
is too. Wine and [MetalCL](https://github.com/metalsharp/MetalCL) are under the LGPL. [docs/licenses.md](docs/licenses.md) lists
all projects that this one builds on. The Folding@home cores are not covered by it, since this repository does not distribute them.
