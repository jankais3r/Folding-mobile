#!/bin/sh
# Builds build/FoldingMobile.ipa without Xcode.
#  macOS: Command Line Tools with Swift 6.3 or newer (clang, swiftc, ld); signed ad hoc with ldid or codesign.
#  Linux: the Swift toolchain from swift.org (fetched into build/deps), lld 16 or newer, and ldid.
#  Both:  the iPhoneOS 26.5 SDK, which tools/sdk.sh finds or fetches into build/deps. The app needs iOS 26.
# The IPA is ad-hoc signed only; re-sign it with your own certificate (Sideloadly, AltStore,
# zsign, codesign...). Make sure the signer also signs everything in Frameworks.
#
# Cores: no core binaries live in this repository. The build downloads the macOS arm64 cores
# listed in cores.manifest.json (a8, a9, aa) from the Folding@home servers into
# build/deps/cores, takes the newest version it finds, checks pinned SHA-256s
# (tools/fetch_cores.py) and converts them to iOS dylibs (tools/collect_cores.py).
#   CORES_OFFLINE=1            use only the download cache
#   CORES_STRICT=1             refuse a newer core version that is not pinned in the manifest
#   CORES="pkg|dir ..."        use these local packages/folders instead of downloading
#   SDK=... SWIFTC=...         another SDK or compiler; TOOLCHAIN=... on Linux: the usr folder of a Swift toolchain
#   GPU_WINE=1                 include MetalCL, the Windows runtime and the GPU cores, to fold GPU units.
#                              Needs gpu/build_gpu.sh and gpu/wine/build_windows.sh to have been run once. The cores are
#                              downloaded from the Folding@home servers, or taken from GPU_CORES="<unpacked folder named core28-8.3.1> ..."
#   GAME_MODE=0                don't ask iOS for Game Mode while the app is open full screen
#                              (Info.plist GCSupportsGameMode + games category)
set -eu
HERE=$(cd "$(dirname "$0")" && pwd)
OUT="$HERE/build"; DEPS=${DEPS:-"$OUT/deps"}
CORES=${CORES:-}
CORES_OFFLINE=${CORES_OFFLINE:-}
CORES_STRICT=${CORES_STRICT:-}
GAME_MODE=${GAME_MODE:-1}
GPU_WINE=${GPU_WINE:-}; GPU_CORES=${GPU_CORES:-}
APP="$OUT/Payload/FoldingMobile.app"
mkdir -p "$DEPS"

SDK=${SDK:-$(sh "$HERE/tools/sdk.sh" 26.5 "$DEPS")}
if [ "$(uname)" = Darwin ]; then
  # without Xcode: only what the Command Line Tools have
  CLANG=clang; SWIFTC=${SWIFTC:-swiftc}; SWIFT_EXTRA=""; LLD=""
  if command -v ldid >/dev/null; then SIGN=ldid
  elif [ -x "$HOME/theos/toolchain/linux/iphone/bin/ldid" ]; then SIGN="$HOME/theos/toolchain/linux/iphone/bin/ldid"
  else SIGN=codesign; fi
else
  TOOLCHAIN=${TOOLCHAIN:-"$DEPS/swift/usr"}
  if [ ! -x "$TOOLCHAIN/bin/swiftc" ]; then
    . /etc/os-release
    V=6.4.4; U=$(echo "$VERSION_ID" | tr -d .)
    echo "fetching Swift $V from swift.org"
    rm -rf "$DEPS/swift"; mkdir -p "$DEPS/swift"
    curl -fsSL "https://download.swift.org/swift-$V-release/ubuntu$U/swift-$V-RELEASE/swift-$V-RELEASE-ubuntu$VERSION_ID.tar.gz" | tar xz -C "$DEPS/swift" --strip-components 1
    # Its modules for Linux get in the way of the SDK's, and clang finds the ones it needs only by their names.
    (cd "$TOOLCHAIN/lib/swift" && rm -rf dispatch os Block CoreFoundation _FoundationCShims _foundation_unicode &&
      for m in SwiftShims SwiftOverlayShims _SwiftConcurrencyShims _SynchronizationShims; do ln -sfn shims $m; done)
  fi
  L=$(command -v ld64.lld || command -v ld64.lld-20 || command -v ld64.lld-19 || command -v ld64.lld-18) || { echo "lld is missing"; exit 1; }
  # Without the version of a Darwin linker, clang doesn't tell lld the platform.
  CLANG="$TOOLCHAIN/bin/clang"; SWIFTC=${SWIFTC:-"$TOOLCHAIN/bin/swiftc"}
  LLD="-fuse-ld=$L -mlinker-version=907"; SWIFT_EXTRA="-use-ld=$L -Xclang-linker -mlinker-version=907"
  # Apple's linker looks into SubFrameworks by itself, and passes over a framework that has only headers.
  SWIFT_EXTRA="$SWIFT_EXTRA -Xlinker -F$SDK/System/Library/SubFrameworks -Xlinker --ignore-auto-link-option=CoreAudioTypes"
  SIGN=ldid; command -v ldid >/dev/null || { echo "ldid is missing"; exit 1; }
fi
echo "SDK: $SDK"
V=$($SWIFTC --version 2>&1 | sed -n 's/.*Swift version \([0-9]*\)\.\([0-9]*\).*/\1 \2/p' | head -1)
echo "Swift: $V"
# shellcheck disable=SC2086
set -- $V
[ "$((${1:-0} * 100 + ${2:-0}))" -ge 603 ] || { echo "The iOS 26.5 SDK needs Swift 6.3 or newer. Update the Command Line Tools (System Settings > General > Software Update)."; exit 1; }
echo "signer: $SIGN"
TARGET=arm64-apple-ios26.0
O="$OUT/obj"; mkdir -p "$O"

echo "== shim"
SHIM="$O/fahshim.framework"; rm -rf "$SHIM"; mkdir -p "$SHIM"
$CLANG -target $TARGET -isysroot "$SDK" -O2 -Wall -dynamiclib $LLD \
  -install_name @rpath/fahshim.framework/fahshim -Wl,-reexport-lSystem -Wl,-reexport_framework,Security -Wl,-reexport_framework,IOKit \
  -o "$SHIM/fahshim" "$HERE/shim/fahshim.c"
python3 -I "$HERE/tools/loads.py" --merge "$SHIM/fahshim"   # changes nothing after Apple's linker
cp "$HERE/shim/Info.plist" "$SHIM/"

echo "== cores (download from the Folding@home servers, convert to iOS dylibs)"
if [ -n "$CORES" ]; then
  PKGS=$CORES
else
  PKGS=$(python3 -I "$HERE/tools/fetch_cores.py" --manifest "$HERE/cores.manifest.json" --cache "$DEPS/cores" \
    ${CORES_OFFLINE:+--offline} ${CORES_STRICT:+--strict}) || { echo "core download failed"; exit 1; }
fi
rm -rf "$O/cores"
# shellcheck disable=SC2086
python3 -I "$HERE/tools/collect_cores.py" --out "$O/cores" --converter "$HERE/tools/core2dylib.py" --manifest "$HERE/cores.manifest.json" $PKGS

echo "== app"
for f in xtc cputime; do $CLANG -target $TARGET -isysroot "$SDK" -O2 -Wall -c -o "$O/$f.o" "$HERE/app/C/$f.c"; done
$CLANG -target $TARGET -isysroot "$SDK" -O2 -Wall -fobjc-arc -c -o "$O/background.o" "$HERE/app/C/background.m"
AVAILABLE=""
[ "$(uname)" = Darwin ] || { AVAILABLE="$O/available.o"; $CLANG -target $TARGET -isysroot "$SDK" -O2 -Wall -c -o "$AVAILABLE" "$HERE/app/C/available.c"; }
$SWIFTC $SWIFT_EXTRA -target $TARGET -sdk "$SDK" -swift-version 5 -O -whole-module-optimization -parse-as-library -module-cache-path "$OUT/modules" \
  -module-name FoldingMobile -Xlinker -rpath -Xlinker @executable_path/Frameworks \
  -import-objc-header "$HERE/app/C/app.h" \
  -o "$O/FoldingMobile" "$HERE"/app/Sources/*.swift "$O/xtc.o" "$O/cputime.o" "$O/background.o" $AVAILABLE

echo "== bundle"
rm -rf "$OUT/Payload"; mkdir -p "$APP/Frameworks"
BUILD=$(date -u +%Y%m%d%H%M)
if [ "$GAME_MODE" = 1 ]; then GM=true; GC='<key>LSApplicationCategoryType</key><string>public.app-category.games</string>'; else GM=false; GC=''; fi
sed -e "s/@BUILD@/$BUILD/" -e "s/@GAMEMODE@/$GM/g" -e "s#@GAMECAT@#$GC#" "$HERE/app/res/Info.plist" > "$APP/Info.plist"
echo "Game Mode: $GM"
printf 'APPL????' > "$APP/PkgInfo"
cp "$O/FoldingMobile" "$APP/"
cp "$O/cores/"*.dylib "$APP/Frameworks/"; chmod 755 "$APP/Frameworks/"*.dylib
cp -R "$SHIM" "$APP/Frameworks/"
cp "$O/cores/cores.json" "$APP/"
cp "$HERE/app/res/icons/"*.png "$APP/"
mkdir -p "$APP/verify"; cp "$HERE/verify/readme.txt" "$HERE/verify/verify.bat" "$HERE/verify/verify.py" "$APP/verify/"   # for a PC, see app/Sources/Verification.swift
FRAMEWORKS="$APP/Frameworks/fahshim.framework"
if [ -n "$GPU_WINE" ]; then
  G="$OUT/gpu/ios"
  [ -f "$G/libfahdoubles.dylib" ] && [ -d "$G/MetalCLCompiler.framework" ] || { echo "run gpu/build_gpu.sh first (libfahdoubles.dylib or MetalCL is missing in $G)"; exit 1; }
  cp "$G/libfahdoubles.dylib" "$APP/Frameworks/"
  cp -R "$G/MetalCL.framework" "$G/MetalCLCompiler.framework" "$APP/Frameworks/"
  FRAMEWORKS="$FRAMEWORKS $APP/Frameworks/MetalCL.framework $APP/Frameworks/MetalCLCompiler.framework"
  G="$OUT/gpu/windows"
  [ -f "$G/libfahwine.dylib" ] || { echo "run gpu/wine/build_windows.sh first (nothing in $G)"; exit 1; }
  if [ -z "$GPU_CORES" ]; then
    # Only the archive's OpenCL side: the CUDA and HIP libraries are 280 to 450 MB and of no use here.
    for t in $(python3 -I "$HERE/tools/fetch_cores.py" --manifest "$HERE/gpu/wine/cores.manifest.json" --cache "$DEPS/cores" ${CORES_OFFLINE:+--offline} ${CORES_STRICT:+--strict}); do
      n=$(basename "$t" | sed -E 's/^fahcore-([0-9a-f]+)-windows.*-([0-9.]+)\.tar\.bz2$/core\1-\2/')
      rm -rf "$O/gpucores/$n"; mkdir -p "$O/gpucores/$n"
      tar -xjf "$t" -C "$O/gpucores/$n" --strip-components 1 --exclude '*CUDA*' --exclude '*HIP*' --exclude 'cufft*' --exclude 'nvrtc*' --exclude 'hiprtc*' --exclude 'amd_comgr*'
      GPU_CORES="$GPU_CORES $O/gpucores/$n"
    done
  fi
  [ -n "$GPU_CORES" ] || { echo "GPU core download failed"; exit 1; }
  cp "$G/libfahwine.dylib" "$APP/Frameworks/"
  cp -R "$G/arm64ec-windows" "$G/nls" "$G/prefix-template.tar.gz" "$G/jit.js" "$APP/"
  mkdir -p "$APP/gpucores"
  for c in $GPU_CORES; do cp -R "$c" "$APP/gpucores/"; done
  chmod -R u+w "$APP/gpucores"
  # shellcheck disable=SC2086
  python3 -I "$HERE/gpu/wine/list_cores.py" --manifest "$HERE/gpu/wine/cores.manifest.json" --cache "$DEPS/cores" --out "$APP/gpucores.json" $GPU_CORES
  echo "Windows runtime included, with $(ls "$APP/gpucores" | tr '\n' ' ')"
fi

echo "== sign (ad hoc) and package"
python3 -I "$HERE/tools/loads.py" "$APP"
if [ "$SIGN" = codesign ]; then
  # shellcheck disable=SC2086
  codesign -f -s - "$APP/Frameworks/"*.dylib $FRAMEWORKS
  codesign -f -s - --entitlements "$HERE/app/res/entitlements.plist" "$APP/FoldingMobile"
else
  for f in "$APP/Frameworks/"*.dylib; do "$SIGN" -S "$f"; done
  for f in $FRAMEWORKS; do "$SIGN" -S "$f/$(basename "$f" .framework)"; done
  "$SIGN" -S"$HERE/app/res/entitlements.plist" "$APP/FoldingMobile"
fi
rm -f "$OUT/FoldingMobile.ipa"
(cd "$OUT" && zip -qr -9 FoldingMobile.ipa Payload)
ls -la "$OUT/FoldingMobile.ipa"
echo "build $BUILD, cores: $(python3 -c 'import json,sys; print(", ".join(c["name"] + " " + c["version"] for c in json.load(open(sys.argv[1]))))' "$O/cores/cores.json")"
