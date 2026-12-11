# Stage 0: bootstrap compiler built by the host compiler (MSVC cl.exe on
# Windows, the system GCC/clang on Linux). Not optimized: it only has to build
# the later stages, merge profiles and (on Linux) run BOLT.

include(${CMAKE_CURRENT_LIST_DIR}/HyperOpt-Common.cmake)

if(HYPEROPT_WINDOWS)
  set(LLVM_ENABLE_PROJECTS "clang;lld" CACHE STRING "")
  set(LLVM_ENABLE_ZLIB OFF CACHE STRING "")
  set(LLVM_ENABLE_ZSTD OFF CACHE STRING "")
else()
  set(LLVM_ENABLE_PROJECTS "clang;lld;bolt" CACHE STRING "")
endif()
# compiler-rt provides the profile runtime the instrumented stage links against.
set(LLVM_ENABLE_RUNTIMES "compiler-rt" CACHE STRING "")
set(COMPILER_RT_BUILD_SANITIZERS OFF CACHE BOOL "")
set(COMPILER_RT_BUILD_XRAY OFF CACHE BOOL "")
set(COMPILER_RT_BUILD_LIBFUZZER OFF CACHE BOOL "")
set(COMPILER_RT_BUILD_MEMPROF OFF CACHE BOOL "")
set(COMPILER_RT_BUILD_CTX_PROFILE OFF CACHE BOOL "")
set(COMPILER_RT_INCLUDE_TESTS OFF CACHE BOOL "")

set(LLVM_INCLUDE_TESTS OFF CACHE BOOL "")
set(CLANG_INCLUDE_TESTS OFF CACHE BOOL "")
set(CLANG_ENABLE_STATIC_ANALYZER OFF CACHE BOOL "")
set(CLANG_ENABLE_ARCMT OFF CACHE BOOL "")
