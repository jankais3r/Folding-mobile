#!/bin/bash
# Builds the Windows runtime that the real GPU cores run in, into build/gpu/windows:
#   libfahwine.dylib     Wine's native side and server from Madeira, MetalCL's Wine module, and our launcher
#   arm64ec-windows/     the Windows libraries a core needs, with FEX (xtajit64.dll) and MetalCL as OpenCL.dll
#   nls/, prefix-template.tar.gz, jit.js
# Run gpu/build_gpu.sh first: this links its MetalCL.framework. Needs bison 3 and flex. GPU_WORK, JOBS, SDK as there.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd); ROOT=$(cd "$HERE/../.." && pwd)
OUT=$ROOT/build; W=${GPU_WORK:-$OUT/gpu}; MIN=${MIN:-17.4}; R=$OUT/gpu/windows
MADEIRA=fbad430; MADEIRA_WINE=ddf92babc5ba71f4586cc4713f5a8eb39f63d39b
MINGW=20260421
mkdir -p "$W/src" "$W/build" "$W/log" "$R"; W=$(cd "$W" && pwd)
SDK=${SDK:-$(sh "$ROOT/tools/sdk.sh" 16.5 "$OUT/deps")}
[ -d "$OUT/gpu/ios/MetalCL.framework" ] || { echo "run gpu/build_gpu.sh first"; exit 1; }
bison --version 2>/dev/null | head -1 | grep -q ' 3\.' || { echo "bison 3 is missing"; exit 1; }
export IOS_SDK=$SDK IOS_MIN=$MIN
if [ "$(uname)" = Darwin ]; then JOBS=${JOBS:-$(sysctl -n hw.ncpu)}; HOST=macos-universal; else JOBS=${JOBS:-$(nproc)}; HOST=ubuntu-22.04-x86_64; fi
step() { echo "== $1"; }
run() { l="$W/log/$1.log"; shift; "$@" > "$l" 2>&1 || { grep -iE "error|undefined" "$l" | head -20; tail -5 "$l"; echo "failed, see $l"; exit 1; }; }

step "sources"
S=$W/src/madeira
[ -d "$S/.git" ] || git clone -q --filter=blob:none https://github.com/willfaust/Madeira.git "$S"
git -C "$S" checkout -q -f "$MADEIRA"
[ -f "$S/wine/configure" ] || git -C "$S" submodule update --init --depth 1 wine
[ "$(git -C "$S/wine" rev-parse HEAD)" = "$MADEIRA_WINE" ] || { echo "another Wine than $MADEIRA_WINE"; exit 1; }
git -C "$S" apply "$HERE/../patches/madeira.patch"
[ -d "$S/research/freetype" ] || git clone -q --depth 1 --branch VER-2-13-3 https://github.com/freetype/freetype.git "$S/research/freetype"
T=$W/llvm-mingw-$MINGW-ucrt-$HOST
[ -d "$T" ] || curl -fsSL "https://github.com/mstorsjo/llvm-mingw/releases/download/$MINGW/llvm-mingw-$MINGW-ucrt-$HOST.tar.xz" | tar xJ -C "$W"
# Our xcrun comes first: Madeira's scripts call it. llvm-mingw comes last: its clang is not for iOS.
SHIM=$W/build/shim; mkdir -p "$SHIM"; chmod +x "$HERE/bin/xcrun"
if [ "$(uname)" != Darwin ]; then
  for t in ar nm ranlib objcopy; do ln -sf "$(command -v llvm-$t || command -v llvm-$t-18)" "$SHIM/$t"; done
  ln -sf "$(command -v llvm-libtool-darwin || command -v llvm-libtool-darwin-18 || ls /usr/lib/llvm-*/bin/llvm-libtool-darwin | tail -1)" "$SHIM/libtool"
fi
printf '#!/bin/sh\nexec "%s" -sdk iphoneos clang -isysroot "%s" "$@"\n' "$HERE/bin/xcrun" "$SDK" > "$SHIM/ios-clang"; chmod +x "$SHIM/ios-clang"
export PATH="$HERE/bin:$SHIM:$PATH:$T/bin"

step "Wine: configuration and generated headers"
B=$W/build/wine-tools; mkdir -p "$B"
cd "$B"
[ -f config.status ] || run wine-tools-configure "$S/wine/configure" --enable-archs=arm64ec --without-x --without-freetype --disable-tests
run wine-tools make -j"$JOBS" __tooldeps__
I=$W/build/wine-ios; mkdir -p "$I"
cd "$I"
[ -f config.status ] || run wine-ios-configure "$S/wine/configure" --host=aarch64-apple-darwin --with-wine-tools="$B" --enable-archs=arm64ec \
  --without-x --without-freetype --disable-tests CC=ios-clang
make -k -j"$JOBS" $(cd "$S/wine/include" && ls ./*.idl | sed 's|^\./|include/|; s/\.idl$/.h/') > "$W/log/wine-headers.log" 2>&1 || true # some make none
for h in config.h wtypes.h dwrite.h; do [ -f "include/$h" ] || { echo "$h was not made, see $W/log/wine-headers.log"; exit 1; }; done
ln -sfn "$I" "$S/wine/build-macos"; ln -sfn "$I" "$S/wine/build-arm64ec" # the names that Madeira's scripts use

step "FreeType"
cd "$S"
# shellcheck disable=SC2086
run freetype-cmake cmake -G Ninja -S research/freetype -B build/freetype-ios/build -DCMAKE_TOOLCHAIN_FILE="$HERE/../ios.cmake" -DIOS_SDK="$SDK" -DIOS_MIN="$MIN" \
  -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=OFF -DFT_DISABLE_ZLIB=ON -DFT_DISABLE_BZIP2=ON -DFT_DISABLE_PNG=ON -DFT_DISABLE_HARFBUZZ=ON -DFT_DISABLE_BROTLI=ON
run freetype ninja -C build/freetype-ios/build

STAMP=$W/build/wine-native.done; WANT=$(cat "$HERE/../patches/madeira.patch" "$HERE/ios_sdk_compat.h" "$HERE/build_windows.sh" | cksum)
if [ "$(cat "$STAMP" 2>/dev/null)" != "$WANT" ]; then
  step "Wine's native side and server for iOS"
  rm -rf build/{wineserver,win32u-unix,ntdll-unix}/obj "$STAMP"
  run wineserver bash build/wineserver/build.sh &
  p1=$!
  run win32u bash build/win32u-unix/build.sh &
  p2=$!
  # Video is left out on purpose, and its script stops there at the end: what counts are the objects.
  bash build/ntdll-unix/build.sh > "$W/log/ntdll.log" 2>&1 || true
  wait $p1; wait $p2
  bad=$(grep 'FAILED$' "$W/log/ntdll.log" | grep -v winegstreamer || true)
  [ -z "$bad" ] || { echo "$bad"; exit 1; }

  # The server's own variables: ntdll has some of the same name.
  R1=""; for v in supported_machines supported_machines_count native_machine server_start_time; do R1="$R1 --redefine-sym _$v=_ws_$v"; done
  OBJCOPY=$(command -v llvm-objcopy || command -v llvm-objcopy-18 || echo "$T/bin/llvm-objcopy")
  # shellcheck disable=SC2086
  "$OBJCOPY" $R1 app/Madeira/libwineserver.a
  echo "$WANT" > "$STAMP"
fi

step "MetalCL's Wine module"
M=$W/src/MetalCL; G=$W/build/metalcl-wine; mkdir -p "$G"
python3 "$M/tools/gen/gen_wine.py" --xml "$M/tools/gen/cl.xml" --icd "$M/vendor/opencl-headers/CL/cl_icd.h" --out "$G" "$M"/src/core/runtime/*.mm > /dev/null
CL="-I$M/vendor/opencl-headers -I$M/include -I$G"
rm -rf "$R/arm64ec-windows"; mkdir -p "$R/arm64ec-windows"
# shellcheck disable=SC2086
arm64ec-w64-mingw32-clang -shared -O2 -w $CL -I"$M/src/wine/pe" -o "$R/arm64ec-windows/metalcl.dll" "$M/src/wine/pe/metalcl.c" "$M/src/wine/pe/direct3d.c" "$G/pe.gen.c" "$G/metalcl.def" -lntdll
printf 'int __stdcall DllMain(void *i, unsigned int r, void *p) { return 1; }\n' > "$G/opencl.c"
arm64ec-w64-mingw32-windres -O res "$M/src/wine/rc/opencl.rc" -o "$G/opencl.res"
arm64ec-w64-mingw32-clang -shared -O2 -o "$R/arm64ec-windows/opencl.dll" "$G/opencl.c" "$G/opencl.res" "$G/opencl.def" -lkernel32
python3 "$HERE/mark_builtin.py" "$R/arm64ec-windows/metalcl.dll"
U="-O2 -fPIC -fvisibility=hidden -w -DWINE_UNIX_LIB -D__WINESRC__ -D_WIN64 -D__wine_unix_call_funcs=metalcl_unix_call_funcs -D__wine_unix_call_wow64_funcs=metalcl_unix_call_wow64_funcs"
# shellcheck disable=SC2086
for f in "$M/src/wine/unix/metalcl.c" "$G/unix.gen.c"; do
  ios-clang $U $CL -I"$M/src/wine/unix" -I"$M/src/wine" -I"$I/include" -I"$S/wine/include" -c "$f" -o "$G/$(basename "$f" .c).o"
done

step "the launcher"
ios-clang -O2 -fobjc-arc -Wall -fvisibility=hidden -c "$HERE/fahwine.m" -o "$G/fahwine.o"
ios-clang -O2 -fvisibility=hidden -c "$HERE/stubs.c" -o "$G/stubs.o"
ios-clang -O2 -Wall -fvisibility=hidden -c "$HERE/apart.c" -o "$G/apart.o"
SYNC=""; [ -f "$SDK/usr/include/os/os_sync_wait_on_address.h" ] || SYNC="$HERE/../compat"
ios-clang -O2 -Wall -Wno-unused-parameter -fvisibility=hidden ${SYNC:+-I"$SYNC"} -c "$HERE/documented.c" -o "$G/documented.o"
ios-clang -O2 -fvisibility=hidden -c "$S/app/Madeira/PrefixExtractor.c" -o "$G/prefix.o"
N=build/ntdll-unix/obj
rm -f "$N"/wg_parser_apple_ios.o "$N"/winegstreamer_unixlib.o "$N"/gnutls_symtab_ios.o "$N"/{bcrypt,secur32,crypt32}_unixlib.o "$N"/libntdll_unix.a
WEAK=$(sed 's/#.*//' "$HERE/optional_hooks.txt" | tr -s ' \n' '\n' | sed '/^$/d; s/^/-Wl,-U,_/' | tr '\n' ' ')
# shellcheck disable=SC2086
run fahwine ios-clang -dynamiclib -o "$R/libfahwine.dylib" -install_name @rpath/libfahwine.dylib "$G"/{fahwine,apart,documented,stubs,prefix,metalcl,unix.gen}.o ${SYNC:+"$SYNC/os_sync.tbd"} "$N"/*.o \
  -Wl,-force_load,app/Madeira/libwineserver.a -Wl,-force_load,app/Madeira/libwin32u_unix.a $WEAK \
  -F"$OUT/gpu/ios" -framework MetalCL -framework Foundation -framework CoreFoundation -framework Security -framework AudioToolbox -framework CoreText \
  -framework CoreGraphics -framework IOKit -framework UIKit -lobjc -liconv -lresolv -lz

step "Windows libraries"
python3 "$HERE/pick_libraries.py" "$S/app/Madeira/arm64ec-windows" "$R/arm64ec-windows"
rm -rf "$R/nls"; mkdir -p "$R/nls"; cp "$S"/app/Madeira/nls/*.nls "$R/nls/"
cp "$S/app/Madeira/prefix-template.tar.gz" "$R/"; cp "$S/app/Madeira/madeira-jit.js" "$R/jit.js"
du -sh "$R"/*
echo "Done."
