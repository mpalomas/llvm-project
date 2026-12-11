# hyperopt: a faster clang/lld toolchain (LLVM 23.1.7)

This directory builds clang/clang-cl, clang-scan-deps, lld/lld-link, clangd,
clang-tidy and clang-format so that they **run faster** than stock LLVM release
binaries. It does this by layering four techniques:

| Technique | Windows | Linux | What it buys |
|---|:---:|:---:|---|
| mimalloc v3 static override (in every executable) | yes | yes | faster `malloc`/`new`: biggest win for clang-scan-deps and lld |
| PGO (IR-level, trained on real builds; optional CSPGO) | yes | yes | ~15–25% on clang |
| ThinLTO | yes | yes | cross-module inlining, smaller hot paths |
| BOLT (post-link layout) | no (ELF only) | yes | ~10–20% on top of PGO+LTO |
| `-march=x86-64-v3` | yes | yes | AVX2/BMI/FMA for the toolchain itself |

Expected: clang about 1.6–1.85x faster on Linux and about 1.3–1.6x on Windows,
compared with stock binaries. clang-scan-deps and lld gain the most from mimalloc.
Measure on your own code with `bench/bench.py` (see below).

These are not compiler flags for *your* programs: the toolchain produces exactly
the same code it would without this work. Only the compiler and linker run faster.

## Quick start

### Windows (VS 2022/2026 with the C++ workload, CMake ≥ 3.29, Ninja, Python 3, Git)

```powershell
# From any PowerShell; the script enters the VS developer environment itself.
pwsh -File hyperopt\build-windows.ps1 -TrainProject C:\dev\my-project
# -> C:\llvm-hyperopt\23.1.7\bin\clang-cl.exe, lld-link.exe, clang-scan-deps.exe, ...
```

### Linux (GCC or clang, CMake ≥ 3.29, Ninja, Python 3, Git, zlib/zstd dev packages)

```bash
sudo mkdir -p /opt/llvm-hyperopt && sudo chown $USER /opt/llvm-hyperopt
hyperopt/build-linux.sh --train-project ~/dev/my-project
# -> /opt/llvm-hyperopt/23.1.7/bin/clang, ld.lld, clang-scan-deps, ...
```

Both scripts run named **stages** and can resume: `-From Train` / `--from Train`,
`-To S1` / `--to S1`.

| Stage | What it does |
|---|---|
| `S0` | Bootstrap clang/lld/compiler-rt (+BOLT on Linux) with the host compiler (MSVC `cl.exe` on Windows). |
| `Mimalloc` | Clone the pinned mimalloc, build its static-override object with the S0 clang. |
| `S1` | Build IR-instrumented clang, lld, clang-scan-deps. |
| `Train` | Run `train/train.py` with the instrumented tools, merge `hyperopt-ir.profdata`. |
| `S1b`, `TrainCS` | Optional (`-CSPGO` / `--cspgo`): context-sensitive PGO round. |
| `S2` | Final PGO + ThinLTO + mimalloc build, `install-distribution`. |
| `BOLT` | Linux: instrument → train → optimize clang, lld, clang-scan-deps in place. |
| `Verify` | Smoke tests: allocator, no leftover instrumentation, BOLT, hello world. |

**Time and disk (rough):**
- Windows on an i7-11800H: about 4–5 h and about 35 GB in `C:\b\hy`.
- Linux on a Ryzen 9 7900: about 2–2.5 h.
- On Windows, put the work dir on a **Dev Drive** or add a **Defender exclusion** for
  it and for the install dir. Real-time scanning noticeably slows both this build
  and your daily builds with the new toolchain.

## Training data matters most

The profile is only as good as the workload it was collected on. `train/train.py` runs, in both Debug (`-O0 -g`) and Release (`-O2`):

1. **extra**: the SQLite amalgamation (C, compiled and linked) and `harfbuzz.cc` (C++).
2. **modules**: a generated 64-module C++20 project. CMake drives clang-scan-deps
   (P1689), and the project builds and imports module BMIs.
3. **llvm**: a slice of this checkout (Support, IR, Analysis, Sema, TableGen,
   llvm-ar links), plus clang-scan-deps over its compile database.
4. **user**: **your projects** (`-TrainProject` / `--train-project`, repeatable).
   This is where most of the gain comes from: train on the code you actually build.

Your projects are configured with the toolchain under training. On Windows that is `clang-cl` +
`lld-link` by default; pass `-TrainProjectDriver gnu` to use `clang++` instead, which you need
if your project uses C++20 modules through CMake. Extra CMake arguments go through
`-TrainProjectCMakeArg` / `--train-project-cmake-arg`, for example a vcpkg toolchain file.

## Using the toolchain

Windows (from a VS developer shell, so the MSVC STL/CRT/SDK are found):

```powershell
cmake -G Ninja -S . -B build `
  -DCMAKE_C_COMPILER=C:/llvm-hyperopt/23.1.7/bin/clang-cl.exe `
  -DCMAKE_CXX_COMPILER=C:/llvm-hyperopt/23.1.7/bin/clang-cl.exe `
  -DCMAKE_LINKER=C:/llvm-hyperopt/23.1.7/bin/lld-link.exe
# C++20 modules with CMake need the GNU-style driver (CMake has no clang-cl module support):
#   -DCMAKE_CXX_COMPILER=C:/llvm-hyperopt/23.1.7/bin/clang++.exe -DCMAKE_LINKER_TYPE=LLD
```

Linux:

```bash
cmake -G Ninja -S . -B build -DCMAKE_C_COMPILER=/opt/llvm-hyperopt/23.1.7/bin/clang \
  -DCMAKE_CXX_COMPILER=/opt/llvm-hyperopt/23.1.7/bin/clang++ -DCMAKE_LINKER_TYPE=LLD
```

Recommendations for your own projects (from the r/cpp post this work follows):
- **Dev/test builds:** use shared libraries (`BUILD_SHARED_LIBS=ON` in Debug), so editing a test relinks a small DLL/.so.
- **Dependencies:** use prebuilt binaries (vcpkg/Conan binary caches) instead of vendored sources.
- **C++20 modules:** use CMake ≥ 3.28 + Ninja, and the fast clang-scan-deps from this toolchain.
- **Windows debug links:** `/Z7` + `-gcodeview-ghash` + `/DEBUG:GHASH` makes lld-link PDB creation much faster.
- **Linux linker:** lld is already fast. mold is an alternative, but it is a separate project:
  build it with this clang, `-flto=thin`, PGO and BOLT for the same treatment.

## Verify and benchmark

`Verify` checks:
- Windows: `clang-cl --version` prints `Build config: +alloc:mimalloc`.
- Linux: clang does not import `malloc` from libc, and `MIMALLOC_VERBOSE=1` prints the mimalloc banner.
- No `__llvm_prf*` sections remain in the final binaries.
- Linux: `.bolt.org.text` is present in the BOLTed binaries.

Run the full test suites if you want more confidence. They are long, and Linux is enough:
`ninja -C <work>/s2 check-llvm check-clang check-lld`.

`bench/bench.py` compares a baseline toolchain (A) with hyperopt (B). Use **stock LLVM 23.1.7**
release binaries as the baseline. The clang 21 in `C:\Program Files\LLVM` is too old for the
MSVC STL that ships with VS 18.12, which requires clang ≥ 22.

```powershell
$A = "C:/llvm-23.1.7-stock/bin"; $B = "C:/llvm-hyperopt/23.1.7/bin"
# compile: re-run recorded compile commands (use a throwaway build dir; outputs are overwritten)
python hyperopt/bench/bench.py --a $A --b $B --runs 10 compile --cdb build/compile_commands.json --orig-bin $A --limit 40
# scan: clang-scan-deps over a compile database
python hyperopt/bench/bench.py --a $A --b $B scan --cdb build/compile_commands.json --format p1689
# link: re-run the final link of a target
python hyperopt/bench/bench.py --a $A --b $B link --ninja-dir build --target bin/app.exe --orig-bin $A
# build: clean configure + full build with each toolchain
python hyperopt/bench/bench.py --a $A --b $B --runs 3 build --src C:/dev/my-project --config Debug
```

**Benchmark conditions:**
- Laptops are noisy: run on AC power with the "Best performance" power mode, and use
  `--runs 10` or more. With 2 runs, two *identical* toolchains measured 0.93x and 1.98x apart.
- For `compile` and `link`, `--orig-bin` is the bin dir that appears in the recorded commands.
  Configure the benchmark build with toolchain A.

## Options worth knowing

| Option (Windows / Linux) | Default | Notes |
|---|---|---|
| `-March` / `--march` | `x86-64-v3` | Both target CPUs also support `x86-64-v4` (AVX-512), but it brings almost nothing for compiler code, and v3 binaries run on both machines. |
| `-Lto` / `--lto` | `Thin` | `Full` is slower to build, for a marginal gain. |
| `-CSPGO` / `--cspgo` | off | Context-sensitive PGO round: about +1–3% speed, about +1.5 h build. |
| `-Corpus` / `--corpus` | `full` | `light` makes training faster but less representative. Linux BOLT defaults to `light` (`--bolt-corpus`). |
| `--bolt-method lbr` | `instrument` | Sample with `perf` + LBR (Zen 4 has LbrExtV2 on kernel ≥ 6.1) instead of instrumenting. |
| `-MimallocDefines` / `--mimalloc-defines` | empty | For example `MI_DEFAULT_ARENA_EAGER_COMMIT=1`, which may help on Windows. Benchmark first with the `MIMALLOC_ARENA_EAGER_COMMIT=1` env var. |
| `-LinkJobs` / `--link-jobs` | 2 / 4 | ThinLTO links of clang need several GB each. |

## Design notes

- **Why MSVC only builds stage 0 on Windows:** `cl.exe` cannot apply clang's IR PGO or
  ThinLTO to LLVM, and the official LLVM Windows release also builds its final binaries
  with clang-cl. MSVC still supplies the STL, CRT and Windows SDK to every stage.
- **mimalloc on Windows** uses LLVM's `LLVM_INTEGRATED_CRT_ALLOC`, which requires the
  static release CRT (`/MT`). mimalloc ≥ 3.3 overrides the whole `malloc` family,
  `_aligned_*`, `_msize`, `_expand`, `_strdup` and `operator new/delete` when its
  object file `mimalloc.obj` is linked.
  - Known limit: `_dupenv_s`, `_getcwd(NULL)`, `_fullpath(NULL)` and `_tempnam` still
    allocate from the CRT heap. LLVM, clang and lld do not use them on Windows.
- **The upstream patch:** this branch carries one change to upstream files, in
  `llvm/lib/Support/CMakeLists.txt` and `llvm/CMakeLists.txt`.
  - The old mimalloc integration hard-coded `out/msvc-x64/Release/mimalloc-static.lib`
    from a VS2019 solution plus a 2020 patch to mimalloc.
  - The new cache variable `LLVM_INTEGRATED_CRT_ALLOC_LIB` takes the object file built by
    mimalloc's own CMake. If it is not set, `<dir>/build/mimalloc.obj` and then the legacy
    path are searched.
- **mimalloc on Linux:** no source change. `mimalloc.o` goes first in
  `CMAKE_EXE_LINKER_FLAGS`, so every executable, including libstdc++'s `operator new`,
  uses mimalloc. Shared libraries are not affected, and neither is the runtimes build.
- **Pins:** mimalloc and the training sources are pinned with commit or SHA-256 in
  `versions.txt`. Bumping mimalloc means editing three lines.

## Files

```
hyperopt/
  versions.txt                 pinned external inputs
  build-windows.ps1            Windows pipeline
  build-linux.sh               Linux pipeline (adds BOLT)
  caches/HyperOpt-Common.cmake       shared options
  caches/HyperOpt-Stage0.cmake       bootstrap compiler
  caches/HyperOpt-Optimized.cmake    -march, mimalloc, static runtimes (S1, S1b, S2)
  caches/HyperOpt-Instrumented.cmake IR/CS instrumented stage
  caches/HyperOpt-Final.cmake        PGO + LTO + distribution
  train/train.py               training corpus driver
  train/modules-sample/        generated C++20 modules project
  bench/bench.py               A/B benchmark
```

## Maintaining the fork

All changes live on the branch `hyperopt/23.x`: this directory plus the small CMake patch.

**One-time setup:**

1. Create the fork at https://github.com/llvm/llvm-project/fork. **Uncheck** "Copy the
   `main` branch only", so `release/*` branches exist in the fork.
2. In the fork's **Settings → Actions**, choose **Disable actions**. Otherwise LLVM's CI
   workflows run, and fail, on every push.
3. Rewire the local clone and push the branch:

```powershell
git remote rename origin upstream
git remote add origin https://github.com/<you>/llvm-project.git
git config --add remote.upstream.fetch "+refs/heads/release/23.x:refs/remotes/upstream/release/23.x"
git fetch upstream release/23.x
git push -u origin hyperopt/23.x
#   If the push fails with "shallow update not allowed" (this clone is shallow):
#   git fetch --deepen=1000 upstream   (or: git fetch --unshallow upstream, ~3 GB), then push again
```

**New point release (23.1.8, ...):** replay the patches on top.

```powershell
git fetch upstream release/23.x
git switch hyperopt/23.x
git rebase upstream/release/23.x   # conflicts can only be in llvm/lib/Support/CMakeLists.txt
git push --force-with-lease
git tag hyperopt-23.1.8-1; git push origin hyperopt-23.1.8-1   # tag what you built
```

Also update `LLVM_VERSION` in `versions.txt`. It only changes the default install path.

**New major release (24.x):**

```powershell
git fetch upstream release/24.x
git switch -c hyperopt/24.x upstream/release/24.x
git cherry-pick upstream/release/23.x..hyperopt/23.x
```

**On the Linux machine:**

```bash
git clone --branch hyperopt/23.x --depth 50 https://github.com/<you>/llvm-project.git
```
