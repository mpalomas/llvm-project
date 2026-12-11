# Final stage: the toolchain you install and use.
# PGO (from the training profile) + ThinLTO + mimalloc + -march=x86-64-v3,
# built by the stage-0 clang. On Linux the result is then BOLT-optimized by
# build-linux.sh (needs --emit-relocs).
#
# Extra inputs (pass with -D before -C):
#   HYPEROPT_PROFDATA   merged .profdata from the training run (required)
#   HYPEROPT_LTO        Thin (default) or Full

# Profile mismatches on functions that changed since training are expected and harmless.
set(HYPEROPT_CFLAGS_EXTRA "-Wno-backend-plugin")
if(NOT CMAKE_HOST_SYSTEM_NAME STREQUAL "Windows")
  # Keep relocations for BOLT; resolve symbols eagerly (no lazy PLT binding).
  set(HYPEROPT_EXE_LDFLAGS_EXTRA "-Wl,--emit-relocs,-znow")
  set(CMAKE_SHARED_LINKER_FLAGS "-Wl,--emit-relocs,-znow" CACHE STRING "")
  set(CMAKE_MODULE_LINKER_FLAGS "-Wl,--emit-relocs,-znow" CACHE STRING "")
endif()

include(${CMAKE_CURRENT_LIST_DIR}/HyperOpt-Optimized.cmake)

if(NOT HYPEROPT_PROFDATA)
  message(FATAL_ERROR "HyperOpt-Final.cmake: pass -DHYPEROPT_PROFDATA=<merged .profdata> before -C")
endif()
if(NOT EXISTS "${HYPEROPT_PROFDATA}")
  message(FATAL_ERROR "HyperOpt-Final.cmake: profile not found: ${HYPEROPT_PROFDATA}")
endif()
set(LLVM_PROFDATA_FILE "${HYPEROPT_PROFDATA}" CACHE FILEPATH "")

if(NOT HYPEROPT_LTO)
  set(HYPEROPT_LTO "Thin")
endif()
set(LLVM_ENABLE_LTO "${HYPEROPT_LTO}" CACHE STRING "")

set(LLVM_ENABLE_PROJECTS "clang;clang-tools-extra;lld" CACHE STRING "")
if(HYPEROPT_WINDOWS)
  set(LLVM_ENABLE_RUNTIMES "compiler-rt" CACHE STRING "")
else()
  set(LLVM_ENABLE_RUNTIMES "compiler-rt;libcxx;libcxxabi;libunwind" CACHE STRING "")
  set(LLVM_ENABLE_ZLIB ON CACHE STRING "")
  set(LLVM_ENABLE_ZSTD ON CACHE STRING "")
  set(LLVM_USE_STATIC_ZSTD ON CACHE BOOL "")
endif()

set(LLVM_INSTALL_TOOLCHAIN_ONLY ON CACHE BOOL "")
set(LLVM_DISTRIBUTION_COMPONENTS
  clang
  clang-resource-headers
  clang-scan-deps
  lld
  clangd
  clang-tidy
  clang-format
  clang-apply-replacements
  clang-include-cleaner
  builtins
  runtimes
  llvm-ar
  llvm-ranlib
  llvm-lib
  llvm-dlltool
  llvm-nm
  llvm-objcopy
  llvm-objdump
  llvm-readobj
  llvm-strip
  llvm-size
  llvm-strings
  llvm-symbolizer
  llvm-cxxfilt
  llvm-profdata
  llvm-cov
  llvm-dwp
  llvm-rc
  llvm-ml
  llvm-pdbutil
  CACHE STRING "")
