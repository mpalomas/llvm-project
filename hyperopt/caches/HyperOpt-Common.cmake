# Options shared by every hyperopt stage. Included by the stage caches.
#
# Inputs (pass with -D *before* -C on the cmake command line):
#   HYPEROPT_MARCH          ISA for the toolchain binaries (default x86-64-v3).
#                           Ignored for stage 0 (built by the host compiler).
#   HYPEROPT_MIMALLOC_DIR   Windows: mimalloc source checkout (dir name must end
#                           in "mimalloc"), used for LLVM_INTEGRATED_CRT_ALLOC.
#   HYPEROPT_MIMALLOC_OBJ   mimalloc static override object (mimalloc.obj/.o).
#   HYPEROPT_LINK_JOBS      Max concurrent link jobs (ThinLTO links are memory hungry).

if(CMAKE_HOST_SYSTEM_NAME STREQUAL "Windows")
  set(HYPEROPT_WINDOWS ON)
else()
  set(HYPEROPT_WINDOWS OFF)
endif()

set(CMAKE_BUILD_TYPE Release CACHE STRING "")
set(LLVM_ENABLE_ASSERTIONS OFF CACHE BOOL "")
set(LLVM_ENABLE_EXPENSIVE_CHECKS OFF CACHE BOOL "")
# Host target only. Extend (e.g. "X86;AArch64;WebAssembly") if you cross-compile.
set(LLVM_TARGETS_TO_BUILD "X86" CACHE STRING "")

set(LLVM_INCLUDE_EXAMPLES OFF CACHE BOOL "")
set(LLVM_INCLUDE_BENCHMARKS OFF CACHE BOOL "")
set(LLVM_INCLUDE_DOCS OFF CACHE BOOL "")
set(LLVM_ENABLE_BINDINGS OFF CACHE BOOL "")
set(LLVM_ENABLE_LIBXML2 OFF CACHE STRING "")
set(LLVM_ENABLE_LIBEDIT OFF CACHE BOOL "")
set(LLVM_ENABLE_Z3_SOLVER OFF CACHE BOOL "")
set(LLVM_ENABLE_DIA_SDK OFF CACHE BOOL "")

# Static executables: faster calls (no PLT/GOT), and BOLT sees the whole program.
set(LLVM_LINK_LLVM_DYLIB OFF CACHE BOOL "")
set(LLVM_BUILD_LLVM_DYLIB OFF CACHE BOOL "")
set(CLANG_LINK_CLANG_DYLIB OFF CACHE BOOL "")

if(HYPEROPT_LINK_JOBS)
  set(LLVM_PARALLEL_LINK_JOBS "${HYPEROPT_LINK_JOBS}" CACHE STRING "")
endif()

# Only compiler-rt's builtins and profile runtime are needed while bootstrapping.
# The final stage overrides these to also ship sanitizers etc.
set(COMPILER_RT_BUILD_BUILTINS ON CACHE BOOL "")
set(COMPILER_RT_BUILD_PROFILE ON CACHE BOOL "")
set(COMPILER_RT_BUILD_ORC OFF CACHE BOOL "")
