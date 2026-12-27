# The parts of the app

The app is one process with a SwiftUI interface. It has no app extensions, uses no third-party Swift packages, and calls
only functions of iOS that Apple's headers document.

## Folders of the repository

| Folder | What is in it |
| --- | --- |
| `app/Sources`, `app/C`, `app/res` | the app: Swift, a little C and Objective-C, the Info.plist, entitlements and icons |
| `shim` | `fahshim.framework`, which stands between the CPU cores and iOS |
| `tools` | what the build runs: download the cores, convert them, check that iOS will load the result |
| `gpu` | OpenCL on Metal, the check of the GPU's double precision, and the Windows runtime |
| `verify` | the scripts for a Windows PC that calculate a unit again |
| `testflight` | what `build_testflight.sh` needs besides |

## The app's sources

| File | What it does |
| --- | --- |
| `Engine.swift` | The center: settings, units, charger, heat, starting and stopping the CPU core. A timer runs its `tick()` every two seconds. |
| `CoreBridge.swift` | Loads and runs a CPU core through the shim. `CoreInfo` says which cores this build has. |
| `GPUFolding.swift` | The same for GPU units: start, pause, progress. `GPUFolding.supported` says whether this build can fold them. |
| `Windows.swift` | StikDebug, and running a Windows program with `libfahwine` |
| `MetalCL.swift` | The check of the GPU's doubles |
| `WorkUnit.swift` | A unit, as its folder on the device describes it: progress, deadline, points |
| `FahNet.swift`, `HTTP.swift`, `FJSON.swift`, `Identity.swift` | Folding@home's protocol, the requests, JSON whose text can be signed, and the keys |
| `Verification.swift` | The export for a PC, and which cores have passed |
| `Background.swift`, `StatusPicture.swift` | Folding while another app is on the screen |
| `Dimmer.swift`, `Load.swift`, `Pace.swift` | The black screen, how busy the processors are, and a unit's speed |
| `Views.swift`, `AccountView.swift`, `StatsView.swift`, `ViewerView.swift`, … | The pages |

## On the device

The folder `Documents`, which the Files app shows too, is laid out like the desktop client's:

```
Documents/
  FAHClient/work/<unit>/        one folder for each unit
    wudata_01.dat               the unit, as it was downloaded
    01/                         where the core works: checkpoint, logs, trajectory
    wuinfo_01.dat               its progress, in percent
    logfile_01.txt              its log
    wuresults_01.dat            its results; once this is there, the unit is finished
    unit.json                   the assignment with Folding@home's signatures; only for units from the servers
    mobile.json                 what the app notes about the unit
  logs/                         the app's log, and those of Wine, MetalCL and the cores
```

`unit.json` contains your passkey, as the request does that it records. The keys that sign requests are in
`Library/Application Support`, which the Files app doesn't show.

A folder without `unit.json` is a unit that somebody copied there. The app folds it, but never sends its results.

## A unit's way

1. `Engine.getWork` asks an assignment server for a unit and downloads it from the work server ([network](network.md)).
   If the assignment names a core that isn't in this build, the unit goes back at once.
2. `Engine.startFolding` or `startGPU` takes the unit that is due first and starts its core
   ([CPU](cpu-cores.md), [GPU](gpu-cores.md)).
3. The core writes its progress into files, and the app reads them every two seconds. The step in between comes from the
   core's memory (CPU) or from MetalCL (GPU).
4. The core ends with an exit code. 100 means that the unit is finished. 102 means that it was stopped and goes on from its
   checkpoint later. After some others the unit can't be completed, and goes back to the server.
5. If the core has passed the [check on a PC](verification.md), `FahNet.upload` sends the results. The unit's folder is
   deleted, and the unit goes into the history.
