#!/usr/bin/env python3
"""Run the hyperopt PGO/BOLT training corpus with a given toolchain.

The corpus exercises the three binaries we optimize:
  * clang / clang-cl   compiling real C and C++ (Debug -O0 -g and Release -O2)
  * clang-scan-deps    C++20 module dependency scanning (P1689) and header scans
  * lld / lld-link     linking executables, with and without debug info (PDB)

Corpus items (each run for every --config):
  extra    sqlite3 amalgamation (C, compiled and linked) and harfbuzz.cc (C++)
  modules  generated C++20 modules project (CMake + Ninja, clang-scan-deps)
  llvm     a slice of this LLVM checkout (heavy template C++, real links)
  user     your own CMake projects (--project), the most representative data

Modes:
  pgo   The toolchain is IR-PGO instrumented. LLVM_PROFILE_FILE is pointed at
        --profile-dir for build steps (and at a scratch dir for configure steps,
        whose try_compile noise is thrown away).
  bolt  The toolchain is BOLT-instrumented (Linux). Its .fdata files land where
        the instrumentation baked them; pass --fdata-dir/--merge-fdata so they
        are merged after every step and disk use stays bounded.

Must run inside a Visual Studio developer environment on Windows
(build-windows.ps1 takes care of that).
"""

import argparse
import hashlib
import os
import shutil
import subprocess
import sys
import time
import urllib.request
import zipfile
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

HERE = Path(__file__).resolve().parent
HYPEROPT = HERE.parent
REPO = HYPEROPT.parent
IS_WIN = os.name == "nt"
EXE = ".exe" if IS_WIN else ""
# Sources clang-scan-deps can handle (compile databases also list .asm/.S etc.).
CXX_SUFFIXES = {".c", ".cc", ".cpp", ".cxx", ".c++", ".cppm", ".ixx"}


def log(msg):
    print(f"[train {time.strftime('%H:%M:%S')}] {msg}", flush=True)


def read_versions():
    versions = {}
    for line in (HYPEROPT / "versions.txt").read_text().splitlines():
        line = line.strip()
        if line and not line.startswith("#") and "=" in line:
            key, value = line.split("=", 1)
            versions[key.strip()] = value.strip()
    return versions


def run(cmd, cwd=None, env=None, check=True, quiet=False):
    cmd = [str(c) for c in cmd]
    if not quiet:
        log("$ " + " ".join(cmd))
    stdout = subprocess.DEVNULL if quiet else None
    result = subprocess.run(cmd, cwd=cwd, env=env, stdout=stdout)
    if check and result.returncode != 0:
        raise SystemExit(f"command failed ({result.returncode}): {' '.join(cmd)}")
    return result.returncode


def rmtree(path):
    if Path(path).exists():
        shutil.rmtree(path, ignore_errors=True)


class Toolchain:
    def __init__(self, bin_dir, aux_dir):
        self.bin = Path(bin_dir).resolve()
        self.aux = Path(aux_dir).resolve() if aux_dir else None

    def find(self, name, required=True):
        for d in (self.bin, self.aux):
            if d is not None:
                p = d / (name + EXE)
                if p.exists():
                    return p
        if required:
            raise SystemExit(f"tool not found: {name} (looked in {self.bin} and {self.aux})")
        return None

    def cmake_args(self, driver, linker_via_cmake=True):
        """CMake arguments selecting this toolchain.

        driver: "cl" (clang-cl + lld-link, Windows only) or "gnu" (clang/clang++).
        """
        if driver == "cl":
            args = [
                f"-DCMAKE_C_COMPILER={self.find('clang-cl').as_posix()}",
                f"-DCMAKE_CXX_COMPILER={self.find('clang-cl').as_posix()}",
                f"-DCMAKE_LINKER={self.find('lld-link').as_posix()}",
            ]
            lib = self.find("llvm-lib", required=False)
            if lib:
                args.append(f"-DCMAKE_AR={lib.as_posix()}")
            return args
        args = [
            f"-DCMAKE_C_COMPILER={self.find('clang').as_posix()}",
            f"-DCMAKE_CXX_COMPILER={self.find('clang++').as_posix()}",
            f"-DCMAKE_CXX_COMPILER_CLANG_SCAN_DEPS={self.find('clang-scan-deps').as_posix()}",
        ]
        if linker_via_cmake:
            args.append("-DCMAKE_LINKER_TYPE=LLD")
        if not IS_WIN:
            for var, tool in (("CMAKE_AR", "llvm-ar"), ("CMAKE_RANLIB", "llvm-ranlib")):
                p = self.find(tool, required=False)
                if p:
                    args.append(f"-D{var}={p.as_posix()}")
        return args


class Session:
    def __init__(self, opts):
        self.opts = opts
        self.tc = Toolchain(opts.tools, opts.aux_tools)
        self.work = Path(opts.work).resolve()
        self.work.mkdir(parents=True, exist_ok=True)
        self.versions = read_versions()
        self.timings = []
        if opts.mode == "pgo":
            if not opts.profile_dir:
                raise SystemExit("--profile-dir is required in pgo mode")
            self.profile_dir = Path(opts.profile_dir).resolve()
            self.profile_dir.mkdir(parents=True, exist_ok=True)
            self.discard_dir = self.work / "discarded-profiles"
        if opts.mode == "bolt" and opts.fdata_dir and not opts.merge_fdata:
            raise SystemExit("--fdata-dir needs --merge-fdata")

    # -- environments -------------------------------------------------------
    def env(self, phase):
        """phase: 'configure' (profiles discarded) or 'build' (profiles kept)."""
        env = os.environ.copy()
        if self.opts.mode == "pgo":
            if phase == "configure":
                self.discard_dir.mkdir(parents=True, exist_ok=True)
                env["LLVM_PROFILE_FILE"] = str(self.discard_dir / "%2m.profraw")
            else:
                # %8m: online merging into at most 8 files per binary.
                env["LLVM_PROFILE_FILE"] = str(self.profile_dir / "%8m.profraw")
        return env

    def after_configure(self):
        if self.opts.mode == "pgo":
            rmtree(self.discard_dir)

    def after_step(self):
        if self.opts.mode == "bolt":
            self.compact_fdata()

    def compact_fdata(self):
        for d in self.opts.fdata_dir or []:
            d = Path(d)
            raws = sorted(d.glob("*.fdata"))
            if not raws:
                continue
            acc = d / "merged.fdata.acc"
            log(f"merging {len(raws)} BOLT profiles in {d}")
            for i in range(0, len(raws), 200):
                chunk = raws[i:i + 200]
                inputs = ([acc] if acc.exists() else []) + chunk
                tmp = d / "merged.fdata.tmp"
                run([self.opts.merge_fdata, *inputs, "-o", tmp], quiet=True)
                os.replace(tmp, acc)
                for f in chunk:
                    f.unlink()

    # -- helpers ------------------------------------------------------------
    def timed(self, name, fn, *args):
        start = time.time()
        fn(*args)
        self.after_step()
        elapsed = time.time() - start
        self.timings.append((name, elapsed))
        log(f"done: {name} in {elapsed:.0f}s")

    def cmake_build(self, name, src, build_dir, config, cmake_args, targets=None):
        rmtree(build_dir)
        run(["cmake", "-G", "Ninja", "-S", src, "-B", build_dir,
             f"-DCMAKE_BUILD_TYPE={config}", "-DCMAKE_EXPORT_COMPILE_COMMANDS=ON",
             *cmake_args], env=self.env("configure"))
        self.after_configure()
        run(["ninja", "-C", build_dir, f"-j{self.opts.jobs}", *(targets or [])],
            env=self.env("build"))

    def finish_build_dir(self, build_dir):
        if not self.opts.keep_builds:
            rmtree(build_dir)

    def default_driver(self):
        return "cl" if IS_WIN else "gnu"

    # -- corpus: extra (sqlite, harfbuzz) -----------------------------------
    def fetch_extra(self):
        v = self.versions
        root = self.work / "extra-src"
        root.mkdir(parents=True, exist_ok=True)
        sqlite_dir = root / v["SQLITE_DIR"]
        if not (sqlite_dir / "sqlite3.c").exists():
            archive = root / "sqlite.zip"
            log(f"downloading {v['SQLITE_URL']}")
            urllib.request.urlretrieve(v["SQLITE_URL"], archive)
            digest = hashlib.sha256(archive.read_bytes()).hexdigest()
            if digest != v["SQLITE_SHA256"]:
                raise SystemExit(f"sqlite sha256 mismatch: {digest}")
            with zipfile.ZipFile(archive) as z:
                z.extractall(root)
        hb_dir = root / "harfbuzz"
        if not (hb_dir / "src" / "harfbuzz.cc").exists():
            rmtree(hb_dir)
            run(["git", "clone", "--quiet", "--depth", "1", "--branch", v["HARFBUZZ_TAG"],
                 v["HARFBUZZ_REPO"], hb_dir])
        head = subprocess.run(["git", "-C", str(hb_dir), "rev-parse", "HEAD"],
                              capture_output=True, text=True).stdout.strip()
        if head != v["HARFBUZZ_COMMIT"]:
            raise SystemExit(f"harfbuzz commit mismatch: {head}")
        return sqlite_dir, hb_dir

    def corpus_extra(self, config):
        sqlite_dir, hb_dir = self.fetch_extra()
        out = self.work / f"extra-{config}"
        rmtree(out)
        out.mkdir(parents=True)
        debug = config == "Debug"
        env = self.env("build")
        if IS_WIN:
            cc = self.tc.find("clang-cl")
            opt = ["/Od", "/Z7"] if debug else ["/O2", "/DNDEBUG"]
            jobs = [
                [cc, "/nologo", "-w", *opt, "/c", sqlite_dir / "sqlite3.c", f"/Fo{out / 'sqlite3.obj'}"],
                [cc, "/nologo", "-w", *opt, "/c", sqlite_dir / "shell.c", f"/I{sqlite_dir}", f"/Fo{out / 'shell.obj'}"],
                [cc, "/nologo", "-w", "/EHsc", "/std:c++17", *opt, "/c", hb_dir / "src" / "harfbuzz.cc",
                 f"/Fo{out / 'harfbuzz.obj'}"],
            ]
            link = [cc, "/nologo", "-fuse-ld=lld", out / "sqlite3.obj", out / "shell.obj",
                    f"/Fe{out / 'sqlite3.exe'}", "/link", "/DEBUG" if debug else "/DEBUG:NONE"]
        else:
            cc, cxx = self.tc.find("clang"), self.tc.find("clang++")
            opt = ["-O0", "-g"] if debug else ["-O2", "-DNDEBUG"]
            jobs = [
                [cc, "-w", *opt, "-c", sqlite_dir / "sqlite3.c", "-o", out / "sqlite3.o"],
                [cc, "-w", *opt, "-c", sqlite_dir / "shell.c", f"-I{sqlite_dir}", "-o", out / "shell.o"],
                [cxx, "-w", "-std=c++17", *opt, "-c", hb_dir / "src" / "harfbuzz.cc", "-o", out / "harfbuzz.o"],
            ]
            link = [cc, "-fuse-ld=lld", out / "sqlite3.o", out / "shell.o", "-o", out / "sqlite3",
                    "-lpthread", "-ldl", "-lm"]
        with ThreadPoolExecutor(max_workers=len(jobs)) as pool:
            codes = list(pool.map(lambda c: run(c, env=env, check=False), jobs))
        if any(codes):
            raise SystemExit("extra corpus compile failed")
        run(link, env=env)
        self.finish_build_dir(out)

    # -- corpus: generated C++20 modules project ----------------------------
    def corpus_modules(self, config):
        build = self.work / f"modules-{config}"
        # CMake only drives clang-scan-deps for the GNU-style driver, so this
        # item always uses clang++ (on Windows: MSVC ABI, linked by lld-link).
        args = self.tc.cmake_args("gnu") + [
            f"-DHYPEROPT_SAMPLE_MODULES={self.opts.sample_modules}"]
        self.cmake_build("modules", HERE / "modules-sample", build, config, args)
        self.finish_build_dir(build)

    # -- corpus: slice of LLVM ----------------------------------------------
    LLVM_TARGETS = {
        "full": ["llvm-tblgen", "clang-tblgen", "FileCheck", "llvm-ar", "LLVMAnalysis",
                 "LLVMTransformUtils", "obj.clangSema"],
        "light": ["llvm-tblgen", "FileCheck", "LLVMCore"],
    }
    LLVM_SCAN_DIRS = {
        "full": ["llvm/lib/Support/", "llvm/lib/IR/", "llvm/lib/Analysis/",
                 "llvm/lib/Transforms/Utils/", "llvm/lib/Object/", "clang/lib/Sema/"],
        "light": ["llvm/lib/Support/", "llvm/lib/IR/"],
    }

    def corpus_llvm(self, config):
        driver = self.default_driver()
        build = self.work / f"llvm-{config}"
        args = self.tc.cmake_args(driver, linker_via_cmake=False) + [
            "-DLLVM_ENABLE_PROJECTS=clang;lld",
            "-DLLVM_TARGETS_TO_BUILD=X86",
            "-DLLVM_ENABLE_LLD=ON",
            "-DLLVM_INCLUDE_TESTS=OFF", "-DCLANG_INCLUDE_TESTS=OFF",
            "-DLLVM_INCLUDE_BENCHMARKS=OFF", "-DLLVM_INCLUDE_EXAMPLES=OFF",
            "-DLLVM_INCLUDE_DOCS=OFF",
            "-DLLVM_ENABLE_ZLIB=OFF", "-DLLVM_ENABLE_ZSTD=OFF", "-DLLVM_ENABLE_LIBXML2=OFF",
            f"-DLLVM_PARALLEL_LINK_JOBS={max(1, self.opts.jobs // 4)}",
        ]
        self.cmake_build("llvm", REPO / "llvm", build, config, args,
                         self.LLVM_TARGETS[self.opts.corpus])
        self.scan_cdb(build, self.LLVM_SCAN_DIRS[self.opts.corpus])
        self.finish_build_dir(build)

    def scan_cdb(self, build, dirs):
        """Run clang-scan-deps over the part of compile_commands.json that was built."""
        import json
        cdb = json.loads((build / "compile_commands.json").read_text())
        repo = REPO.as_posix().lower()
        picked = [e for e in cdb
                  if Path(e["file"]).suffix.lower() in CXX_SUFFIXES
                  and any(Path(e["file"]).as_posix().lower().startswith(f"{repo}/{d}".lower())
                          for d in dirs)]
        if not picked:
            log("warning: no compile commands matched for clang-scan-deps")
            return
        scan_dir = build / "scan"
        scan_dir.mkdir(exist_ok=True)
        (scan_dir / "compile_commands.json").write_text(json.dumps(picked))
        scan = self.tc.find("clang-scan-deps")
        for fmt in ("make", "p1689"):
            code = run([scan, "-compilation-database", scan_dir / "compile_commands.json",
                        "-j", str(self.opts.jobs), f"-format={fmt}"],
                       env=self.env("build"), check=False, quiet=True)
            log(f"clang-scan-deps -format={fmt} over {len(picked)} files: exit {code}")

    # -- corpus: user projects -------------------------------------------------
    def corpus_user(self, config):
        driver = self.opts.user_driver or self.default_driver()
        for i, project in enumerate(self.opts.project or []):
            build = self.work / f"user{i}-{Path(project).name}-{config}"
            args = self.tc.cmake_args(driver) + list(self.opts.project_cmake_arg or [])
            self.cmake_build(f"user:{project}", Path(project).resolve(), build, config, args,
                             self.opts.project_target or None)
            self.finish_build_dir(build)

    # -- main -----------------------------------------------------------------
    def run_all(self):
        items = [i for i in ("extra", "modules", "llvm", "user") if i not in (self.opts.skip or [])]
        for config in self.opts.configs.split(","):
            for item in items:
                if item == "user" and not self.opts.project:
                    continue
                log(f"=== {item} ({config}) ===")
                self.timed(f"{item}-{config}", getattr(self, f"corpus_{item}"), config)
        log("summary:")
        for name, secs in self.timings:
            log(f"  {name:<24} {secs:7.0f}s")
        if self.opts.mode == "pgo":
            n = len(list(self.profile_dir.glob("*.profraw")))
            log(f"{n} .profraw files in {self.profile_dir}")
            if n == 0:
                raise SystemExit("no profiles were written: is the toolchain instrumented?")


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--mode", choices=["pgo", "bolt"], required=True)
    p.add_argument("--tools", required=True, help="bin dir of the toolchain being trained")
    p.add_argument("--aux-tools", help="bin dir with helper tools (llvm-lib, llvm-ar), e.g. stage 0")
    p.add_argument("--work", required=True, help="scratch directory for the training builds")
    p.add_argument("--profile-dir", help="pgo: where .profraw files are written")
    p.add_argument("--fdata-dir", action="append", help="bolt: dir of raw .fdata files to compact (repeatable)")
    p.add_argument("--merge-fdata", help="bolt: path to merge-fdata")
    p.add_argument("--corpus", choices=["full", "light"], default="full",
                   help="size of the LLVM slice (light is meant for BOLT instrumentation)")
    p.add_argument("--configs", default="Debug,Release")
    p.add_argument("--skip", action="append", choices=["extra", "modules", "llvm", "user"])
    p.add_argument("--project", action="append", help="your own CMake project to build (repeatable)")
    p.add_argument("--project-cmake-arg", action="append", help="extra -D for your projects (repeatable)")
    p.add_argument("--project-target", action="append", help="ninja targets for your projects (default: all)")
    p.add_argument("--user-driver", choices=["cl", "gnu"], help="driver for your projects (default: cl on Windows)")
    p.add_argument("--sample-modules", type=int, default=64, help="modules in the generated sample")
    p.add_argument("--jobs", type=int, default=os.cpu_count() or 8)
    p.add_argument("--keep-builds", action="store_true", help="do not delete training build dirs")
    opts = p.parse_args()
    if IS_WIN and "INCLUDE" not in os.environ:
        raise SystemExit("run this from a Visual Studio developer shell (INCLUDE is not set)")
    Session(opts).run_all()


if __name__ == "__main__":
    main()
