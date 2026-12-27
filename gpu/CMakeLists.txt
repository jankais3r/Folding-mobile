# libfahdoubles.dylib: the check of the GPU's doubles before each unit (doubles.cpp). build_gpu.sh runs this.
#   cmake -DMETALCL=<MetalCL source> -DMETALCL_LIB=<MetalCL.framework/MetalCL>
cmake_minimum_required(VERSION 3.20)
project(fahdoubles LANGUAGES C CXX)
set(CMAKE_CXX_STANDARD 14)
add_library(fahdoubles SHARED doubles.cpp)
target_include_directories(fahdoubles PRIVATE ${METALCL}/vendor/opencl-headers)
target_compile_definitions(fahdoubles PRIVATE CL_TARGET_OPENCL_VERSION=300)
target_link_libraries(fahdoubles PRIVATE ${METALCL_LIB})
target_link_options(fahdoubles PRIVATE -Wl,-dead_strip -Wl,-exported_symbol,_fah_*)
set_target_properties(fahdoubles PROPERTIES INSTALL_NAME_DIR "@rpath" BUILD_WITH_INSTALL_RPATH TRUE)
