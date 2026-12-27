# The projects this one builds on

The licenses below are the ones in each project's own license files, at the versions that the build uses.

## In every build

| Project | License | What this project uses of it |
| --- | --- | --- |
| [fah-client-bastet](https://github.com/FoldingAtHome/fah-client-bastet), Folding@home's desktop client | GPL-3.0-or-later | The Swift code follows its protocol, its folders and its estimate of the points. None of its files are here. |
| [C!](https://github.com/CauldronDevelopmentLLC/cbang) (cbang), the client's library | LGPL-2.1-or-later | `FJSON.swift`, `HTTP.swift` and `Identity.swift` write JSON, headers and signatures as it does. None of its files are here. |
| xdrfile, GROMACS' library for trajectories | BSD-2-Clause | `app/C/xtc.c` is a port of its decompression. |

The CPU cores that the build downloads aren't open source, see [below](#not-open-source).

## With GPU folding

| Project | License | What this project uses of it |
| --- | --- | --- |
| [MetalCL](https://github.com/metalsharp/MetalCL) 1.4.0 | LGPL-3.0-or-later; the parts that follow [PoCL](https://github.com/pocl/pocl) are MIT | OpenCL on Metal, with the changes in `gpu/patches` |
| [LLVM and Clang](https://github.com/llvm/llvm-project) 23.1.7, with libclc | Apache-2.0 with LLVM exceptions; older parts of libclc also MIT or NCSA | MetalCL's compiler |
| [llvm-downgrade](https://github.com/JuliaLLVM/llvm-downgrade) | Apache-2.0 with LLVM exceptions | In MetalCL: writes the older bitcode that Metal reads |
| [SPIRV-LLVM-Translator](https://github.com/KhronosGroup/SPIRV-LLVM-Translator) | NCSA | In MetalCL |
| [SPIRV-Headers](https://github.com/KhronosGroup/SPIRV-Headers) | MIT | In MetalCL |
| [OpenCL-Headers](https://github.com/KhronosGroup/OpenCL-Headers) | Apache-2.0 | In MetalCL |
| [Madeira](https://github.com/willfaust/Madeira) | GPL-3.0-or-later, with an additional permission for Apple's shader converter, which isn't used here | Wine and FEX for iOS, the script for StikDebug, and the model for `gpu/wine/fahwine.m`; with the changes in `gpu/patches` |
| [Wine](https://www.winehq.org) 11.4, [Madeira's fork](https://github.com/willfaust/wine) | LGPL-2.1-or-later | The Windows libraries, the server, the registry and the fonts |
| [FEX](https://github.com/FEX-Emu/FEX), [Madeira's fork](https://github.com/willfaust/FEX) | MIT; Madeira's changes GPL-3.0-or-later | Translates x86-64 code to ARM |
| [FreeType](https://freetype.org) 2.13.3 | FreeType License or GPL-2.0-or-later | Linked into Wine's native side |

Wine's libraries contain parts of further projects: [musl](https://musl.libc.org) (MIT), [LibTomCrypt](https://www.libtom.net)
(public domain or WTFPL), [zlib](https://zlib.net) (zlib), [libpng](http://www.libpng.org) (libpng-2.0),
[libjpeg](https://ijg.org) (IJG: "this software is based in part on the work of the Independent JPEG Group") and
[LibTIFF](https://libtiff.gitlab.io/libtiff/) (libtiff).

FEX contains [{fmt}](https://github.com/fmtlib/fmt) (MIT), [xxHash](https://github.com/Cyan4973/xxHash) (BSD-2-Clause),
[Berkeley SoftFloat 3e](https://github.com/ucb-bar/berkeley-softfloat-3) (BSD-3-Clause),
[Cephes](https://www.netlib.org/cephes/) (BSD), [rpmalloc](https://github.com/willfaust/rpmalloc) (0BSD; Madeira's changes
GPL-3.0-or-later), [unordered_dense](https://github.com/martinus/unordered_dense) (MIT),
[range-v3](https://github.com/ericniebler/range-v3) (BSL-1.0), [tiny-json](https://github.com/rafagafe/tiny-json) (MIT) and
[cpp-optparse](https://github.com/Sonicadvance1/cpp-optparse) (MIT).

## Used beside the app, but not part of it

| Project | License | For |
| --- | --- | --- |
| [StikDebug](https://github.com/StikDebug/StikDebug) | AGPL-3.0 | Installed by the user; gives the app executable memory for GPU folding |
| [ldid](https://github.com/ProcursusTeam/ldid) | AGPL-3.0 | Signs the IPA ad hoc, where codesign isn't used |
| [llvm-mingw](https://github.com/mstorsjo/llvm-mingw) | ISC for its scripts; the tools are LLVM's (Apache-2.0 with LLVM exceptions) and mingw-w64's (several permissive licenses) | Compiles MetalCL's Windows side. Its runtime becomes part of `opencl.dll` and `metalcl.dll`. |
| [Swift](https://github.com/swiftlang/swift) | Apache-2.0 with the Swift runtime exception | Compiles the app, when it is built on Linux |
| [OpenMM](https://github.com/openmm/openmm) | MIT; its CUDA and OpenCL platforms LGPL | `verify/verify.py`, on the PC |
| [NumPy](https://github.com/numpy/numpy) | BSD-3-Clause | `verify/verify.py` |
| [Python](https://www.python.org) | PSF-2.0 | The build's scripts and `verify/` |

## Not open source

| What | Terms |
| --- | --- |
| Folding@home's cores a8, a9 (GROMACS), 27 and 28 (OpenMM) | [Folding@home's license](https://ftp.riken.jp/Linux/gentoo-portage/licenses/FAH-EULA-2014) doesn't allow passing them on or changing them. The build downloads them from Folding@home, and none are in this repository. GROMACS (LGPL-2.1-or-later) and OpenMM themselves are open source. The GPU cores also bring OpenSSL, zlib and Microsoft's C++ runtime. |
| Apple's iPhoneOS SDK | Apple's Xcode and SDK agreement. `tools/sdk.sh` takes it from a copy on GitHub if none is installed. |
| `msvc-runtime` | Microsoft's terms. `verify/verify.py` installs it on the PC for OpenMM. |

## What follows from this

- With GPU folding, the app contains Madeira's code and is under the **GPL, version 3 or later**, as a whole. All other
  licenses in the table for it allow that.
- Without it, the app's own code still follows fah-client-bastet, which is under the same license.
- Whoever passes on a build has to pass on the source code, these notices and the license texts too. The cores stand in the
  way of that in any case.
