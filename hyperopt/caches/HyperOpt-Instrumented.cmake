# Stage 1: IR-PGO instrumented clang, lld and clang-scan-deps, built by the
# stage-0 clang. Running the training corpus with these binaries produces the
# .profraw files that drive the final build.
#
# For the optional context-sensitive pass (CSPGO), the build script passes
# -DLLVM_BUILD_INSTRUMENTED=CSIR -DLLVM_PROFDATA_FILE=<ir.profdata>
# -DLLVM_ENABLE_LTO=Thin on top of this cache.

include(${CMAKE_CURRENT_LIST_DIR}/HyperOpt-Optimized.cmake)

set(LLVM_BUILD_INSTRUMENTED IR CACHE STRING "")
set(LLVM_ENABLE_PROJECTS "clang;lld" CACHE STRING "")
set(LLVM_ENABLE_RUNTIMES "" CACHE STRING "")
# No LTO for the IR-instrumented build: instrumentation happens before the
# LTO pipeline, so the profile matches the final ThinLTO build anyway.
set(LLVM_ENABLE_LTO OFF CACHE STRING "")

set(LLVM_INCLUDE_TESTS OFF CACHE BOOL "")
set(CLANG_INCLUDE_TESTS OFF CACHE BOOL "")
