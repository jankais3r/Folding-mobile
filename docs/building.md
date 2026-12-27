# Building the app

| Script | Makes | Needs |
| --- | --- | --- |
| `build_ios.sh` | `build/FoldingMobile.ipa`, signed ad hoc, for you to sign and install | A Mac with the Command Line Tools (Swift 6.3 or newer), or Linux. No Xcode. |
| `gpu/build_gpu.sh`, `gpu/wine/build_windows.sh` | the parts for GPU folding, once | cmake, ninja, python3, bison 3, flex; an hour or more, 12 GB |
| `build_testflight.sh` | `build/testflight/export/FoldingMobile.ipa`, signed for App Store Connect, CPU only | A Mac with Xcode 26 or newer and a paid Apple Developer membership |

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

## TestFlight: `build_testflight.sh`

```sh
TEAM=ABCDE12345 BUNDLE_ID=com.example.folding ./build_testflight.sh             # builds and signs
TEAM=ABCDE12345 BUNDLE_ID=com.example.folding UPLOAD=1 ./build_testflight.sh    # and uploads
TEAM=ABCDE12345 BUNDLE_ID=com.example.folding DEVICE=1 ./build_testflight.sh    # for your own registered devices
```

Before the first run:

1. In Xcode > Settings > Accounts, sign in with your developer account. Or make an API key in App Store Connect and set
   `API_KEY`, `API_KEY_ID` and `API_ISSUER`.
2. Choose a bundle ID of your own. The one in the Info.plist, `org.foldingathome.mobile`, isn't yours to register.
3. Register at least one device, for example by connecting it to Xcode once. Xcode signs the archive for development first, and
   that needs one.
4. For an upload, create an app with this bundle ID in App Store Connect.

App Store Connect asks about encryption after each upload. The app uses HTTPS, SHA-256 and RSA signatures from iOS itself.

### What it does differently

The script leaves the app's sources as they are. `testflight/prepare.py` puts together what an upload needs besides, all of
it in `build/testflight`:

- **An Xcode project**, made anew for each build from the files that are there. You can open it in Xcode.
- **The CPU cores as frameworks**, because App Store Connect refuses
  [loose libraries](https://developer.apple.com/forums/thread/125796). Each gets an Info.plist and the load
  command `LC_ENCRYPTION_INFO_64`, which says what part of the file Apple encrypts. Apple's linker writes it for iOS, and the
  cores come from a Mac.
- **An icon catalog** with the large icon, and **privacy manifests** (`testflight/*.xcprivacy`) with the reasons for the calls
  that [Apple wants reasons for](https://developer.apple.com/documentation/bundleresources/describing-use-of-required-reason-api).
- **A shorter Info.plist**, without StikDebug's links and the task for background GPU work, and no special entitlements.

### What stands in the way

The script hasn't been run with Xcode yet, only with a stand-in for `xcodebuild`, and nothing has been uploaded.

**In the app**

- **GPU folding isn't possible.** It needs a debugger to attach, and iOS allows that only for apps signed for development. So
  the build leaves out the GPU parts, and the app says that GPU support was not compiled in.
- **The cores mention functions that iOS doesn't document**, such as `IOPMAssertionCreateWithName` and
  `SecTrustCopyAnchorCertificates`. The shim answers these calls, so iOS's own are never used. But Apple's check may go by the
  names.
- **Game Mode.** It is for games, and the app says it is one (`LSApplicationCategoryType`). A reviewer may object.
  `GAME_MODE=0` leaves it out.

**In the licenses**

- **An upload passes on Folding@home's cores**, in a changed form. [Their license](https://ftp.riken.jp/Linux/gentoo-portage/licenses/FAH-EULA-2014)
  allows neither. This needs Folding@home's permission.
- **The GPL** covers parts of the app. The Free Software Foundation
  [has called it incompatible](https://lwn.net/Articles/391423) with the App Store's terms, which restrict what users may do with
  their copy. The copyright holders can allow it.

**In Apple's review**

Up to 100 testers from your own team can use a build without a review. For testers from outside, Apple
[reviews the first build](https://developer.apple.com/help/app-store-connect/test-a-beta-version/overview-of-testflight/) by the
[App Review Guidelines](https://developer.apple.com/app-store/review/guidelines/). Difficult for this app are

- 2.4.2: apps mustn't drain the battery quickly, generate much heat, or run unrelated background processes;
- 2.5.4: background modes are for their intended purpose. The app uses "audio" for its picture-in-picture window, and plays
  nothing;
- the name and the bundle ID, which suggest an app by Folding@home.

A TestFlight build expires after 90 days.
