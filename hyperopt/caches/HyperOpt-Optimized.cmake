# Settings shared by the stages built by the stage-0 clang (instrumented, CSIR
# and final): target ISA, mimalloc, static runtimes, lld.
#
# The including cache may set these normal variables before including this file:
#   HYPEROPT_CFLAGS_EXTRA       appended to CMAKE_C_FLAGS / CMAKE_CXX_FLAGS
#   HYPEROPT_EXE_LDFLAGS_EXTRA  appended to the executable linker flags

include(${CMAKE_CURRENT_LIST_DIR}/HyperOpt-Common.cmake)

if(NOT HYPEROPT_MARCH)
  set(HYPEROPT_MARCH "x86-64-v3")
endif()

# clang-cl accepts -march= directly, so the same flag works on both platforms.
string(STRIP "-march=${HYPEROPT_MARCH} ${HYPEROPT_CFLAGS_EXTRA}" _hyperopt_cflags)
set(CMAKE_C_FLAGS "${_hyperopt_cflags}" CACHE STRING "")
set(CMAKE_CXX_FLAGS "${_hyperopt_cflags}" CACHE STRING "")

set(LLVM_ENABLE_LLD ON CACHE BOOL "")

if(HYPEROPT_WINDOWS)
  # Static release CRT: required for the integrated allocator, and avoids
  # cross-DLL calls into the CRT.
  set(CMAKE_MSVC_RUNTIME_LIBRARY "MultiThreaded" CACHE STRING "")
  if(HYPEROPT_MIMALLOC_DIR)
    set(LLVM_INTEGRATED_CRT_ALLOC "${HYPEROPT_MIMALLOC_DIR}" CACHE PATH "")
    if(HYPEROPT_MIMALLOC_OBJ)
      set(LLVM_INTEGRATED_CRT_ALLOC_LIB "${HYPEROPT_MIMALLOC_OBJ}" CACHE FILEPATH "")
    endif()
  endif()
  set(LLVM_ENABLE_ZLIB OFF CACHE STRING "")
  set(LLVM_ENABLE_ZSTD OFF CACHE STRING "")
  if(HYPEROPT_EXE_LDFLAGS_EXTRA)
    set(CMAKE_EXE_LINKER_FLAGS "${HYPEROPT_EXE_LDFLAGS_EXTRA}" CACHE STRING "")
  endif()
else()
  # Linux: link mimalloc.o first into every executable. An object file always
  # wins over libc's malloc, so the whole process (including libstdc++'s
  # operator new) uses mimalloc. Shared libraries are deliberately left alone.
  set(_hyperopt_exe_ldflags "")
  if(HYPEROPT_MIMALLOC_OBJ)
    set(_hyperopt_exe_ldflags "${HYPEROPT_MIMALLOC_OBJ}")
  endif()
  if(HYPEROPT_EXE_LDFLAGS_EXTRA)
    string(APPEND _hyperopt_exe_ldflags " ${HYPEROPT_EXE_LDFLAGS_EXTRA}")
  endif()
  string(STRIP "${_hyperopt_exe_ldflags}" _hyperopt_exe_ldflags)
  set(CMAKE_EXE_LINKER_FLAGS "${_hyperopt_exe_ldflags}" CACHE STRING "")
  # Avoid PLT calls into libstdc++.
  set(LLVM_STATIC_LINK_CXX_STDLIB ON CACHE BOOL "")
endif()
