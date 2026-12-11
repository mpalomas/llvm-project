#!/usr/bin/env bash
# Build the hyperopt LLVM toolchain on Linux:
#   mimalloc + PGO (+ optional CSPGO) + ThinLTO + BOLT, for x86-64-v3.
#
# Stages (run in order; resume with --from, stop with --to):
#   S0        bootstrap clang/lld/bolt/compiler-rt with the host compiler
#   Mimalloc  fetch the pinned mimalloc, build mimalloc.o (static override) with S0 clang
#   S1        IR-instrumented clang, lld, clang-scan-deps
#   Train     run train/train.py with S1, merge into hyperopt-ir.profdata
#   S1b       (--cspgo) context-sensitive instrumented build (IR profile + ThinLTO)
#   TrainCS   (--cspgo) train again, merge IR + CS into hyperopt.profdata
#   S2        final PGO + ThinLTO + mimalloc build, installed to --install
#   BOLT      BOLT clang, lld and clang-scan-deps in the install tree
#   Verify    smoke tests
#
# Examples:
#   hyperopt/build-linux.sh
#   hyperopt/build-linux.sh --train-project ~/dev/myproj --from Train
#   hyperopt/build-linux.sh --cspgo --bolt-method lbr
set -euo pipefail

HYPEROPT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HYPEROPT/.." && pwd)"
CACHES="$HYPEROPT/caches"

ver() { grep -E "^$1=" "$HYPEROPT/versions.txt" | head -n1 | cut -d= -f2-; }
LLVM_VERSION="$(ver LLVM_VERSION)"

WORK="${HOME}/b/hy"
INSTALL="/opt/llvm-hyperopt/${LLVM_VERSION}"
FROM="S0"
TO="Verify"
CSPGO=0
CORPUS="full"
BOLT_CORPUS="light"
BOLT_METHOD="instrument"
MARCH="x86-64-v3"
LTO="Thin"
JOBS="$(nproc)"
LINK_JOBS=4
HOST_CC="${CC:-cc}"
HOST_CXX="${CXX:-c++}"
MIMALLOC_DEFINES=""
TRAIN_ARGS=()

usage() {
  sed -n '2,19p' "$0" | sed 's/^# \{0,1\}//'
  cat <<EOF

Options:
  --work DIR                 work directory (default: $WORK)
  --install DIR              install prefix (default: $INSTALL)
  --from STAGE / --to STAGE  run a subset of stages
  --cspgo                    add a context-sensitive PGO round
  --train-project DIR        your own CMake project as training data (repeatable)
  --train-project-cmake-arg A  extra -D for your projects (repeatable)
  --corpus full|light        PGO training corpus size (default: full)
  --bolt-corpus full|light   BOLT training corpus size (default: light)
  --bolt-method instrument|lbr  BOLT profile collection (default: instrument)
  --march ARCH               -march for the toolchain (default: x86-64-v3)
  --lto Thin|Full            (default: Thin)
  --jobs N / --link-jobs N
  --host-cc CC / --host-cxx CXX   compilers for stage 0 (default: \$CC/\$CXX or cc/c++)
  --mimalloc-defines DEFS    e.g. "MI_DEFAULT_ARENA_EAGER_COMMIT=1"
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --work) WORK="$2"; shift 2 ;;
    --install) INSTALL="$2"; shift 2 ;;
    --from) FROM="$2"; shift 2 ;;
    --to) TO="$2"; shift 2 ;;
    --cspgo) CSPGO=1; shift ;;
    --train-project) TRAIN_ARGS+=(--project "$2"); shift 2 ;;
    --train-project-cmake-arg) TRAIN_ARGS+=("--project-cmake-arg=$2"); shift 2 ;;
    --corpus) CORPUS="$2"; shift 2 ;;
    --bolt-corpus) BOLT_CORPUS="$2"; shift 2 ;;
    --bolt-method) BOLT_METHOD="$2"; shift 2 ;;
    --march) MARCH="$2"; shift 2 ;;
    --lto) LTO="$2"; shift 2 ;;
    --jobs) JOBS="$2"; shift 2 ;;
    --link-jobs) LINK_JOBS="$2"; shift 2 ;;
    --host-cc) HOST_CC="$2"; shift 2 ;;
    --host-cxx) HOST_CXX="$2"; shift 2 ;;
    --mimalloc-defines) MIMALLOC_DEFINES="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown option: $1" >&2; usage; exit 2 ;;
  esac
done

S0="$WORK/s0"; S0BIN="$S0/bin"
MI_SRC="$WORK/src/mimalloc"; MI_BUILD="$MI_SRC/build"; MI_OBJ="$MI_BUILD/mimalloc.o"
S1="$WORK/s1"; S1B="$WORK/s1cs"; S2="$WORK/s2"
PROF_IR="$WORK/profiles/ir"; PROF_CS="$WORK/profiles/cs"
IR_PROFDATA="$WORK/hyperopt-ir.profdata"; FINAL_PROFDATA="$WORK/hyperopt.profdata"
BOLT_DIR="$WORK/bolt"
BOLT_BINARIES=(clang lld clang-scan-deps)

STAGES=(S0 Mimalloc S1 Train S1b TrainCS S2 BOLT Verify)
stage_index() { local i; for i in "${!STAGES[@]}"; do [[ "${STAGES[$i]}" == "$1" ]] && { echo "$i"; return; }; done; echo "bad stage: $1" >&2; exit 2; }
FROM_I="$(stage_index "$FROM")"; TO_I="$(stage_index "$TO")"
want() {
  local i; i="$(stage_index "$1")"
  [[ $i -ge $FROM_I && $i -le $TO_I ]] || return 1
  if [[ "$1" == S1b || "$1" == TrainCS ]] && [[ $CSPGO -eq 0 ]]; then return 1; fi
  return 0
}
stage() { printf '\n\033[36m==== [%s] %s ====\033[0m\n' "$(date +%H:%M:%S)" "$*"; }
run() { printf '\033[90m> %s\033[0m\n' "$*"; "$@"; }

s0_tool_args() {
  echo "-DCMAKE_C_COMPILER=$S0BIN/clang" "-DCMAKE_CXX_COMPILER=$S0BIN/clang++" \
       "-DCMAKE_AR=$S0BIN/llvm-ar" "-DCMAKE_RANLIB=$S0BIN/llvm-ranlib"
}
# -D inputs for the hyperopt caches; must come before -C.
stage_input_args() {
  echo "-DHYPEROPT_MARCH=$MARCH" "-DHYPEROPT_MIMALLOC_OBJ=$MI_OBJ" "-DHYPEROPT_LINK_JOBS=$LINK_JOBS"
}

train() { # mode tools-dir work-dir [extra train.py args...]
  local mode="$1" tools="$2" twork="$3"; shift 3
  run python3 -I "$HYPEROPT/train/train.py" --mode "$mode" --tools "$tools" --aux-tools "$S0BIN" \
    --work "$twork" --jobs "$JOBS" "$@" "${TRAIN_ARGS[@]}"
}

merge_profiles() { # output inputs...
  local out="$1"; shift
  run "$S0BIN/llvm-profdata" merge "-output=$out" "$@"
  "$S0BIN/llvm-profdata" show --detailed-summary "$out" | grep -E "Total functions|Maximum function count" || true
}

is_bolted() { "$S0BIN/llvm-readelf" -S "$1" 2>/dev/null | grep -q '\.bolt\.org\.text'; }

echo "hyperopt LLVM $LLVM_VERSION: repo=$REPO work=$WORK install=$INSTALL march=$MARCH lto=$LTO cspgo=$CSPGO bolt=$BOLT_METHOD"
for t in cmake ninja python3 git; do command -v "$t" >/dev/null || { echo "$t not found" >&2; exit 1; }; done
mkdir -p "$WORK"

# --- S0 ---------------------------------------------------------------------------
if want S0; then
  stage "S0: bootstrap clang/lld/bolt/compiler-rt with $HOST_CXX"
  run cmake -G Ninja -S "$REPO/llvm" -B "$S0" -C "$CACHES/HyperOpt-Stage0.cmake" \
    "-DCMAKE_C_COMPILER=$HOST_CC" "-DCMAKE_CXX_COMPILER=$HOST_CXX"
  run ninja -C "$S0" -j"$JOBS" clang lld llvm-profdata llvm-ar llvm-ranlib llvm-nm llvm-objdump \
    llvm-readobj llvm-bolt merge-fdata bolt_rt runtimes  # perf2bolt is created by llvm-bolt
fi

# --- mimalloc ---------------------------------------------------------------------
if want Mimalloc; then
  stage "mimalloc $(ver MIMALLOC_TAG): static override object built with S0 clang"
  if [[ ! -d "$MI_SRC/.git" ]]; then
    mkdir -p "$(dirname "$MI_SRC")"
    run git clone --quiet --depth 1 --branch "$(ver MIMALLOC_TAG)" "$(ver MIMALLOC_REPO)" "$MI_SRC"
  fi
  head="$(git -C "$MI_SRC" rev-parse HEAD)"
  [[ "$head" == "$(ver MIMALLOC_COMMIT)" ]] || { echo "mimalloc at $head, expected $(ver MIMALLOC_COMMIT); delete $MI_SRC" >&2; exit 1; }
  rm -rf "$MI_BUILD"
  mi_args=(-G Ninja -S "$MI_SRC" -B "$MI_BUILD" -DCMAKE_BUILD_TYPE=Release
    "-DCMAKE_C_FLAGS=-march=$MARCH" "-DCMAKE_CXX_FLAGS=-march=$MARCH"
    -DMI_OVERRIDE=ON -DMI_BUILD_OBJECT=ON -DMI_BUILD_STATIC=ON -DMI_BUILD_SHARED=OFF
    -DMI_BUILD_TESTS=OFF -DMI_OPT_ARCH=OFF $(s0_tool_args))
  [[ -n "$MIMALLOC_DEFINES" ]] && mi_args+=("-DMI_EXTRA_CPPDEFS=$MIMALLOC_DEFINES")
  run cmake "${mi_args[@]}"
  run cmake --build "$MI_BUILD"
  [[ -f "$MI_OBJ" ]] || { echo "mimalloc build did not produce $MI_OBJ" >&2; exit 1; }
fi

# --- S1 -----------------------------------------------------------------------------
if want S1; then
  stage "S1: IR-instrumented clang/lld/clang-scan-deps"
  rm -rf "$S1"
  run cmake -G Ninja -S "$REPO/llvm" -B "$S1" "-DLLVM_PROFILE_DATA_DIR=$PROF_IR" $(stage_input_args) \
    -C "$CACHES/HyperOpt-Instrumented.cmake" $(s0_tool_args)
  run ninja -C "$S1" -j"$JOBS" clang lld clang-scan-deps
fi

if want Train; then
  stage "Train: run the corpus with the instrumented toolchain"
  rm -rf "$PROF_IR"
  train pgo "$S1/bin" "$WORK/train" --profile-dir "$PROF_IR" --corpus "$CORPUS"
  merge_profiles "$IR_PROFDATA" "$PROF_IR"/*.profraw
  cp -f "$IR_PROFDATA" "$FINAL_PROFDATA"
fi

# --- S1b / TrainCS --------------------------------------------------------------------
if want S1b; then
  stage "S1b: CS-instrumented build (IR profile + ThinLTO)"
  rm -rf "$S1B"
  run cmake -G Ninja -S "$REPO/llvm" -B "$S1B" -DLLVM_BUILD_INSTRUMENTED=CSIR \
    "-DLLVM_PROFDATA_FILE=$IR_PROFDATA" "-DLLVM_CSPROFILE_DATA_DIR=$PROF_CS" -DLLVM_ENABLE_LTO=Thin \
    $(stage_input_args) -C "$CACHES/HyperOpt-Instrumented.cmake" $(s0_tool_args)
  run ninja -C "$S1B" -j"$JOBS" clang lld clang-scan-deps
fi
if want TrainCS; then
  stage "TrainCS: run the corpus with the CS-instrumented toolchain"
  rm -rf "$PROF_CS"
  train pgo "$S1B/bin" "$WORK/train" --profile-dir "$PROF_CS" --corpus "$CORPUS"
  merge_profiles "$FINAL_PROFDATA" "$IR_PROFDATA" "$PROF_CS"/*.profraw
fi

# --- S2 ----------------------------------------------------------------------------------
if want S2; then
  stage "S2: final PGO + $LTO LTO build -> $INSTALL"
  [[ -f "$FINAL_PROFDATA" ]] || { echo "missing $FINAL_PROFDATA: run Train first" >&2; exit 1; }
  mkdir -p "$INSTALL" 2>/dev/null || true
  [[ -w "$INSTALL" ]] || { echo "$INSTALL is not writable: sudo mkdir -p $INSTALL && sudo chown \$USER $INSTALL" >&2; exit 1; }
  rm -rf "$S2"
  run cmake -G Ninja -S "$REPO/llvm" -B "$S2" "-DHYPEROPT_PROFDATA=$FINAL_PROFDATA" "-DHYPEROPT_LTO=$LTO" \
    "-DCMAKE_INSTALL_PREFIX=$INSTALL" $(stage_input_args) -C "$CACHES/HyperOpt-Final.cmake" $(s0_tool_args)
  run ninja -C "$S2" -j"$JOBS" install-distribution
fi

# --- BOLT ---------------------------------------------------------------------------------
if want BOLT; then
  stage "BOLT ($BOLT_METHOD): ${BOLT_BINARIES[*]}"
  mkdir -p "$BOLT_DIR"
  declare -A REAL
  for b in "${BOLT_BINARIES[@]}"; do
    real="$(readlink -f "$INSTALL/bin/$b")"; REAL[$b]="$real"
    prebolt="$BOLT_DIR/$b.prebolt"
    if is_bolted "$real"; then
      [[ -f "$prebolt" ]] || { echo "$real is already BOLTed and $prebolt is missing; reinstall (stage S2)" >&2; exit 1; }
      cp -f "$prebolt" "$real"     # re-run: start again from the PGO+LTO binary
    else
      cp -f "$real" "$prebolt"
    fi
  done

  if [[ "$BOLT_METHOD" == instrument ]]; then
    fdata_args=()
    for b in "${BOLT_BINARIES[@]}"; do
      rm -rf "$BOLT_DIR/fdata/$b"; mkdir -p "$BOLT_DIR/fdata/$b"
      run "$S0BIN/llvm-bolt" "$BOLT_DIR/$b.prebolt" -o "${REAL[$b]}" -instrument \
        "--instrumentation-file=$BOLT_DIR/fdata/$b/prof" --instrumentation-file-append-pid
      fdata_args+=(--fdata-dir "$BOLT_DIR/fdata/$b")
    done
    train bolt "$INSTALL/bin" "$WORK/train-bolt" --corpus "$BOLT_CORPUS" \
      --merge-fdata "$S0BIN/merge-fdata" "${fdata_args[@]}"
    for b in "${BOLT_BINARIES[@]}"; do
      d="$BOLT_DIR/fdata/$b"
      shopt -s nullglob; inputs=("$d"/merged.fdata.ac[c] "$d"/*.fdata); shopt -u nullglob
      [[ ${#inputs[@]} -gt 0 ]] || { echo "no BOLT profile collected for $b" >&2; exit 1; }
      run "$S0BIN/merge-fdata" "${inputs[@]}" -o "$BOLT_DIR/$b.fdata"
    done
  else
    # LBR sampling (Zen 4 / recent Intel): run the uninstrumented binaries under perf.
    command -v perf >/dev/null || { echo "perf not found" >&2; exit 1; }
    run perf record -e cycles:u -j any,u -o "$BOLT_DIR/perf.data" -- \
      python3 -I "$HYPEROPT/train/train.py" --mode bolt --tools "$INSTALL/bin" --aux-tools "$S0BIN" \
      --work "$WORK/train-bolt" --jobs "$JOBS" --corpus "$BOLT_CORPUS" "${TRAIN_ARGS[@]}"
    for b in "${BOLT_BINARIES[@]}"; do
      run "$S0BIN/perf2bolt" "${REAL[$b]}" -p "$BOLT_DIR/perf.data" -o "$BOLT_DIR/$b.fdata"
    done
  fi

  for b in "${BOLT_BINARIES[@]}"; do
    run "$S0BIN/llvm-bolt" "$BOLT_DIR/$b.prebolt" -o "${REAL[$b]}" -data "$BOLT_DIR/$b.fdata" \
      -reorder-blocks=ext-tsp -reorder-functions=cdsort -split-functions -split-all-cold -split-eh \
      -dyno-stats -use-gnu-stack
  done
fi

# --- Verify -------------------------------------------------------------------------------
if want Verify; then
  stage "Verify: $INSTALL"
  bin="$INSTALL/bin"
  "$bin/clang" --version
  real_clang="$(readlink -f "$bin/clang")"
  if "$S0BIN/llvm-nm" -D --undefined-only "$real_clang" | grep -qw malloc; then
    echo "clang imports malloc from libc: mimalloc is not linked in" >&2; exit 1
  fi
  MIMALLOC_VERBOSE=1 "$bin/clang" --version 2>&1 | grep -m1 -i mimalloc || { echo "mimalloc banner missing" >&2; exit 1; }
  if "$S0BIN/llvm-objdump" -h "$real_clang" | grep -q __llvm_prf; then
    echo "clang still contains profile instrumentation" >&2; exit 1
  fi
  for b in "${BOLT_BINARIES[@]}"; do
    if is_bolted "$(readlink -f "$bin/$b")"; then echo "BOLT: $b optimized"; else echo "BOLT: $b NOT optimized"; fi
  done
  tmp="$WORK/verify"; mkdir -p "$tmp"
  cat > "$tmp/hello.cpp" <<'EOF'
#include <cstdio>
#include <string>
#include <vector>
int main() { std::vector<std::string> v{"hyperopt", "ok"}; std::printf("%s %s\n", v[0].c_str(), v[1].c_str()); }
EOF
  run "$bin/clang++" -O2 -fuse-ld=lld "$tmp/hello.cpp" -o "$tmp/hello"
  "$tmp/hello"
  printf '\n\033[32mDone. Toolchain installed in %s\033[0m\n' "$INSTALL"
  echo "Use it: export PATH=$bin:\$PATH, or -DCMAKE_C_COMPILER=$bin/clang -DCMAKE_CXX_COMPILER=$bin/clang++ -DCMAKE_LINKER_TYPE=LLD"
fi
