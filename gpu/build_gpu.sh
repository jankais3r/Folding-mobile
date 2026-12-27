#!/bin/sh
# Builds what GPU folding needs on iOS, from source: MetalCL (OpenCL on Metal) with its compiler, and
# libfahdoubles, which checks the GPU's doubles. Results in build/gpu/ios; then gpu/wine/build_windows.sh.
#   macOS: Command Line Tools, cmake 3.25+, ninja, python3.
#   Linux: clang and lld 18+, cmake 3.25+, ninja, python3.
# Both: the iPhoneOS 16.5 SDK, which tools/sdk.sh finds or fetches.
# The first run builds LLVM twice, for this machine and for iOS: an hour or more, and 12 GB. Every step is
# incremental, so a run that was interrupted goes on where it stopped.
#   GPU_WORK=dir   sources and build folders (default build/gpu)       JOBS=n   compile jobs
#   SDK=...        iPhoneOS SDK                                        MIN=17.4 lowest iOS version
set -eu
HERE=$(cd "$(dirname "$0")" && pwd); ROOT=$(dirname "$HERE")
OUT="$ROOT/build"; W=${GPU_WORK:-"$OUT/gpu"}; MIN=${MIN:-17.4}
mkdir -p "$W/src" "$W/build" "$W/log" "$OUT/gpu/ios"
W=$(cd "$W" && pwd)
METALCL=cc8252b4ffc1f1c3ba0fef6c919e38c9b364097b      # v1.4.0

for t in cmake ninja python3 git clang; do command -v $t >/dev/null || { echo "$t is missing"; exit 1; }; done
SDK=${SDK:-$(sh "$ROOT/tools/sdk.sh" 16.5 "$OUT/deps")}
if [ "$(uname)" = Darwin ]; then CPUS=$(sysctl -n hw.ncpu); LLD=""; else CPUS=$(nproc); LLD="-DLLVM_USE_LINKER=lld -DCMAKE_C_COMPILER=clang -DCMAKE_CXX_COMPILER=clang++"; fi
JOBS=${JOBS:-$CPUS}
echo "SDK: $SDK, $JOBS jobs, in $W"

step() { echo "== $1"; }
run() { # log name, command...
  l="$W/log/$1.log"; shift
  "$@" > "$l" 2>&1 || { grep -iE "error|undefined" "$l" | head -20; tail -5 "$l"; echo "failed, see $l"; exit 1; }
}
fetch() { # folder, repository, commit or tag [, sparse folders]
  d="$W/src/$1"; r=$2; c=$3; shift 3
  [ -f "$d/.fetched-$(basename "$c")" ] && return
  echo "   $r $c"
  [ -d "$d/.git" ] || git init -q "$d"
  if [ $# -gt 0 ]; then git -C "$d" sparse-checkout set --cone "$@"; fi
  git -C "$d" fetch -q --depth 1 --filter=blob:none "https://github.com/$r" "$c"
  git -C "$d" checkout -q -f FETCH_HEAD
  rm -f "$d"/.fetched-*; touch "$d/.fetched-$(basename "$c")"
}

step "sources"
fetch MetalCL metalsharp/MetalCL "$METALCL"
. "$W/src/MetalCL/scripts/versions.sh"
fetch llvm llvm/llvm-project "refs/tags/$LLVM_TAG" llvm clang cmake third-party libc
fetch spvtr KhronosGroup/SPIRV-LLVM-Translator "$TRANSLATOR_COMMIT"
fetch spvh KhronosGroup/SPIRV-Headers "$SPIRV_HEADERS_COMMIT"
P="$HERE/patches/metalcl-1.4.0.patch"
if ! cmp -s "$P" "$W/src/MetalCL/.patched"; then
  git -C "$W/src/MetalCL" checkout -q -f .
  git -C "$W/src/MetalCL" clean -q -f -d src    # files that an earlier patch added
  git -C "$W/src/MetalCL" apply "$P"
  cp "$P" "$W/src/MetalCL/.patched"
fi

N="$W/build/llvm-host"; I="$W/build/llvm-ios-arm64"
COMMON="-DCMAKE_BUILD_TYPE=Release -DLLVM_ENABLE_PROJECTS=clang -DLLVM_TARGETS_TO_BUILD= -DLLVM_ENABLE_PIC=ON
  -DLLVM_ENABLE_ZSTD=OFF -DLLVM_ENABLE_ZLIB=OFF -DLLVM_ENABLE_LIBXML2=OFF -DLLVM_ENABLE_LIBEDIT=OFF -DLLVM_ENABLE_LIBPFM=OFF
  -DLLVM_INCLUDE_TESTS=OFF -DLLVM_INCLUDE_BENCHMARKS=OFF -DLLVM_INCLUDE_EXAMPLES=OFF -DLLVM_INCLUDE_DOCS=OFF
  -DLLVM_ENABLE_BINDINGS=OFF -DCLANG_INCLUDE_TESTS=OFF -DCLANG_INCLUDE_DOCS=OFF -DCLANG_ENABLE_STATIC_ANALYZER=OFF
  -DCLANG_ENABLE_OBJC_REWRITER=OFF -DCLANG_PLUGIN_SUPPORT=OFF"
IOS="-DCMAKE_TOOLCHAIN_FILE=$HERE/ios.cmake -DIOS_SDK=$SDK -DIOS_MIN=$MIN"

# shellcheck disable=SC2086
if [ ! -f "$N/build.ninja" ]; then
  step "configuring LLVM for this machine"
  run llvm-host-cmake cmake -G Ninja -S "$W/src/llvm/llvm" -B "$N" $COMMON $LLD "-DCMAKE_CXX_FLAGS_RELEASE=-O1 -DNDEBUG" "-DCMAKE_C_FLAGS_RELEASE=-O1 -DNDEBUG"
fi
step "LLVM for this machine: the tools that make MetalCL's kernel library (log: $W/log/llvm-host.log)"
run llvm-host ninja -C "$N" -j "$JOBS" llvm-tblgen clang-tblgen clang llvm-as llvm-nm llvm-split opt

# shellcheck disable=SC2086
if [ ! -f "$I/build.ninja" ]; then
  step "configuring LLVM for iOS"
  run llvm-ios-cmake cmake -G Ninja -S "$W/src/llvm/llvm" -B "$I" $COMMON $IOS "-DCMAKE_CXX_FLAGS_RELEASE=-O2 -DNDEBUG" "-DCMAKE_C_FLAGS_RELEASE=-O2 -DNDEBUG" \
    -DLLVM_HOST_TRIPLE=arm64-apple-ios$MIN -DLLVM_DEFAULT_TARGET_TRIPLE=arm64-apple-ios$MIN \
    -DLLVM_BUILD_TOOLS=OFF -DLLVM_BUILD_UTILS=OFF -DCLANG_BUILD_TOOLS=OFF -DCMAKE_CXX_VISIBILITY_PRESET=hidden -DCMAKE_VISIBILITY_INLINES_HIDDEN=ON \
    -DLLVM_NATIVE_TOOL_DIR="$N/bin" -DLLVM_TABLEGEN="$N/bin/llvm-tblgen" -DCLANG_TABLEGEN="$N/bin/clang-tblgen"
fi
step "LLVM and Clang for iOS (log: $W/log/llvm-ios.log)"
run llvm-ios ninja -C "$I" -j "$JOBS" clangCodeGen clangFrontend clangBasic clang-resource-headers LLVMPasses LLVMLinker LLVMBitReader \
  LLVMBitWriter LLVMIRReader LLVMCore LLVMSupport LLVMipo LLVMInstCombine LLVMScalarOpts LLVMTransformUtils LLVMAnalysis LLVMDemangle

step "SPIRV-LLVM-Translator for iOS"
S="$W/build/spvtr-ios-arm64"
# shellcheck disable=SC2086
[ -f "$S/build.ninja" ] || run spvtr-cmake cmake -G Ninja -S "$W/src/spvtr" -B "$S" -DCMAKE_BUILD_TYPE=Release $IOS \
  -DLLVM_DIR="$I/lib/cmake/llvm" -DLLVM_EXTERNAL_SPIRV_HEADERS_SOURCE_DIR="$W/src/spvh" -DLLVM_SPIRV_INCLUDE_TESTS=OFF \
  -DLLVM_SPIRV_BUILD_EXTERNAL=ON -DCMAKE_MACOSX_BUNDLE=OFF -DCMAKE_CXX_VISIBILITY_PRESET=hidden -DCMAKE_VISIBILITY_INLINES_HIDDEN=ON
run spvtr ninja -C "$S" -j "$JOBS" LLVMSPIRVLib
cp "$S/lib/SPIRV/libLLVMSPIRVLib.a" "$I/lib/"
mkdir -p "$I/include/LLVMSPIRVLib"
for h in LLVMSPIRVLib.h LLVMSPIRVOpts.h LLVMSPIRVExtensions.inc; do cp "$W/src/spvtr/include/$h" "$I/include/LLVMSPIRVLib/"; done

step "MetalCL for iOS"
M="$W/build/metalcl-ios"
C="-include $HERE/compat/metal_residency.h -Wno-nullability-completeness"
SYNC=""; [ -f "$SDK/usr/include/os/os_sync_wait_on_address.h" ] || { C="$C -I$HERE/compat"; SYNC="$HERE/compat/os_sync.tbd"; }
# shellcheck disable=SC2086
run metalcl-cmake cmake -G Ninja -S "$W/src/MetalCL" -B "$M" -DCMAKE_BUILD_TYPE=Release $IOS "-DCMAKE_OBJCXX_FLAGS=$C" "-DCMAKE_CXX_STANDARD_LIBRARIES=$SYNC" "-DCMAKE_OBJCXX_STANDARD_LIBRARIES=$SYNC" \
  -DMETALCL_LLVM="$I" -DMETALCL_LLVM_TOOLS="$N" -DPython3_EXECUTABLE="$(command -v python3)"
run metalcl ninja -C "$M" -j "$JOBS" MetalCL MetalCLCompiler

step "the check of the GPU's doubles"
L="$W/build/doubles-ios"
# shellcheck disable=SC2086
run doubles-cmake cmake -G Ninja -S "$HERE" -B "$L" -DCMAKE_BUILD_TYPE=Release $IOS -DMETALCL="$W/src/MetalCL" -DMETALCL_LIB="$M/lib/MetalCL.framework/MetalCL"
run doubles ninja -C "$L" -j "$JOBS"

R="$OUT/gpu/ios"
rm -rf "$R/MetalCL.framework" "$R/MetalCLCompiler.framework"
cp -R "$M/lib/MetalCL.framework" "$M/lib/MetalCLCompiler.framework" "$R/"
cp "$L/libfahdoubles.dylib" "$R/"
du -sh "$R"/*
echo "Done. Now: gpu/wine/build_windows.sh"
