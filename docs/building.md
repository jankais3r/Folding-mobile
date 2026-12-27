# Building the app

| Script | Makes | Needs |
| --- | --- | --- |
| `build_ios.sh` | `build/FoldingMobile.ipa`, signed ad hoc, for you to sign and install | A Mac with the Command Line Tools (Swift 6.3 or newer), or Linux. No Xcode. |
| `gpu/build_gpu.sh`, `gpu/wine/build_windows.sh` | the parts for GPU folding, once | cmake, ninja, python3, bison 3, flex; an hour or more, 12 GB |aid Apple Developer membership |

All that is downloaded or made goes into `build/`, which git ignores. **Never commit or publish it: it contains Folding@home's
cores.**

## The IPA to sign yourself: `build_ios.sh`

```sh
./build_ios.sh                  # CPU only
GPU_WINE=1 ./build_ios.sh       # with GPU folding, after the two scripts in gpu/
```

1. **SDK.** `tools/sdk.sh` finds the iPhoneOS 26.5 SDK or downloads it at a fixed revision. A newer one doesn't work without
   Xcode: SwiftUI has macros since iOS 27, and only Xcode brings the plugins for them.
2. **Shim.** `clang` builds `fahshim.framework`.
3. **Cores.** They are downloaded from Folding@home, checked, and [converted](cpu-cores.md#at-build-time).
4. **App.** One call of `swiftc` for all Swift files, with the C files linked in.
5. **Bundle.** With `GPU_WINE=1`, the Windows runtime, MetalCL and the GPU cores are added.
6. **Check and sign.** `tools/loads.py` looks for what dyld would refuse. Then every binary gets an ad-hoc signature.

The options are listed at the top of the script.

### Signing

iOS installs the app only with a signature from your own certificate. Sideloadly, AltStore, zsign and others do that. Two
things matter:

- The tool has to sign the libraries in `Frameworks/` too.
- For GPU folding it has to be a **development** certificate, so that the app gets `get-task-allow`. StikDebug can't attach
  otherwise.

A free Apple account works, but its signatures expire after 7 days.
