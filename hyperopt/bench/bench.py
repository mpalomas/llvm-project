#!/usr/bin/env python3
"""A/B benchmark two toolchains (e.g. stock LLVM vs hyperopt) on the same machine.

Subcommands:
  compile  re-run compile commands from a compile_commands.json with each toolchain
  scan     run clang-scan-deps over a compile_commands.json with each toolchain
  link     re-run the final link command of a ninja target with each toolchain
  build    clean configure + full build of a CMake project with each toolchain

Toolchain paths in recorded commands are rewritten by replacing --orig-bin (the bin
dir that appears in the commands) with --a / --b. Runs alternate A and B to cancel
out thermal and cache drift; the median of --runs is reported.

Use a throwaway build directory: compile/link re-write the outputs they name.

Examples (Windows, from a VS developer shell):
  python hyperopt/bench/bench.py --a "C:/Program Files/LLVM/bin" --b C:/llvm-hyperopt/23.1.7/bin \\
      compile --cdb C:/b/proj/compile_commands.json --orig-bin "C:/Program Files/LLVM/bin" --limit 40
  python hyperopt/bench/bench.py --a ... --b ... scan --cdb C:/b/proj/compile_commands.json --format p1689
  python hyperopt/bench/bench.py --a ... --b ... link --ninja-dir C:/b/llvm --target clang --orig-bin ...
  python hyperopt/bench/bench.py --a ... --b ... build --src C:/dev/myproj --config Debug
"""

import argparse
import json
import os
import re
import shutil
import statistics
import subprocess
import sys
import tempfile
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent / "train"))
from train import CXX_SUFFIXES, Toolchain  # noqa: E402

IS_WIN = os.name == "nt"


def norm(p):
    return str(Path(p).resolve()).replace("\\", "/")


def short_path(p):
    """Windows 8.3 form (CMake writes e.g. C:/PROGRA~1/LLVM/bin into ninja files)."""
    if not IS_WIN:
        return p
    import ctypes
    buf = ctypes.create_unicode_buffer(32768)
    n = ctypes.windll.kernel32.GetShortPathNameW(str(p), buf, len(buf))
    return buf.value if 0 < n < len(buf) else p


def rewrite(cmd, orig_bin, new_bin):
    """Replace every spelling of orig_bin (long/short, either slash style) with new_bin."""
    orig = norm(orig_bin)
    # Recorded commands are not re-quoted, so the replacement must not contain
    # spaces: use the 8.3 form on Windows (e.g. for C:/Program Files/LLVM/bin).
    new = short_path(norm(new_bin)).replace("\\", "/")
    flags = re.IGNORECASE if IS_WIN else 0
    variants = set()
    for o in (orig, short_path(orig).replace("\\", "/")):
        variants.update({o, o.replace("/", "\\")})
    for o in sorted(variants, key=len, reverse=True):
        cmd = re.sub(re.escape(o), lambda _: new, cmd, flags=flags)
    return cmd


def run_shell(cmd, cwd):
    start = time.perf_counter()
    r = subprocess.run(cmd, shell=True, cwd=cwd, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
    elapsed = time.perf_counter() - start
    if r.returncode != 0:
        raise SystemExit(f"command failed in {cwd}:\n{cmd}\n{r.stderr[-2000:]}")
    return elapsed


def cdb_command(entry):
    if "command" in entry:
        return entry["command"]
    return subprocess.list2cmdline(entry["arguments"]) if IS_WIN else " ".join(
        __import__("shlex").quote(a) for a in entry["arguments"])


def ab(opts, run_a, run_b, what, warmup=True):
    times = {"A": [], "B": []}
    if warmup:
        run_a(), run_b()  # warm-up (file cache, first-touch page faults)
    for i in range(opts.runs):
        order = (("A", run_a), ("B", run_b)) if i % 2 == 0 else (("B", run_b), ("A", run_a))
        for name, fn in order:
            times[name].append(fn())
        print(f"  run {i + 1}/{opts.runs}: A {times['A'][-1]:.2f}s  B {times['B'][-1]:.2f}s", flush=True)
    ma, mb = statistics.median(times["A"]), statistics.median(times["B"])
    print()
    print(f"| {what} | {opts.name_a} (A) | {opts.name_b} (B) | speedup B vs A |")
    print("|---|---:|---:|---:|")
    print(f"| median of {opts.runs} | {ma:.2f}s | {mb:.2f}s | {ma / mb:.2f}x |")


def cmd_compile(opts):
    entries = json.loads(Path(opts.cdb).read_text())
    if opts.match:
        entries = [e for e in entries if re.search(opts.match, e["file"])]
    entries = entries[: opts.limit]
    if not entries:
        raise SystemExit("no compile commands selected")
    print(f"compiling {len(entries)} translation units sequentially per run")

    def make(bin_dir):
        cmds = [(rewrite(cdb_command(e), opts.orig_bin, bin_dir), e["directory"]) for e in entries]
        return lambda: sum(run_shell(c, d) for c, d in cmds)

    ab(opts, make(opts.a), make(opts.b), f"compile {len(entries)} TUs")


def cmd_scan(opts):
    entries = [e for e in json.loads(Path(opts.cdb).read_text())
               if Path(e["file"]).suffix.lower() in CXX_SUFFIXES]
    tmp = Path(tempfile.mkdtemp(prefix="hy-scan-"))
    try:
        def make(bin_dir, tag):
            cdb = tmp / tag / "compile_commands.json"
            cdb.parent.mkdir()
            if opts.orig_bin:
                rewritten = []
                for e in entries:
                    e = dict(e)
                    if "command" in e:
                        e["command"] = rewrite(e["command"], opts.orig_bin, bin_dir)
                    else:
                        e["arguments"] = [rewrite(a, opts.orig_bin, bin_dir) for a in e["arguments"]]
                    rewritten.append(e)
                cdb.write_text(json.dumps(rewritten))
            else:
                cdb.write_text(json.dumps(entries))
            scan = Toolchain(bin_dir, None).find("clang-scan-deps")
            cmd = subprocess.list2cmdline([str(scan), "-compilation-database", str(cdb),
                                           "-j", str(opts.jobs), f"-format={opts.format}"])
            return lambda: run_shell(cmd, str(tmp))

        ab(opts, make(opts.a, "a"), make(opts.b, "b"), f"clang-scan-deps -format={opts.format} ({len(entries)} files)")
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def cmd_link(opts):
    out = subprocess.run(["ninja", "-C", opts.ninja_dir, "-t", "commands", opts.target],
                         capture_output=True, text=True, check=True).stdout.strip().splitlines()
    if not out:
        raise SystemExit("ninja returned no commands")
    link = out[-1]
    print(f"link command ({len(link)} chars): {link[:160]}...")

    def make(bin_dir):
        cmd = rewrite(link, opts.orig_bin, bin_dir)
        return lambda: run_shell(cmd, opts.ninja_dir)

    ab(opts, make(opts.a), make(opts.b), f"link {opts.target}")


def cmd_build(opts):
    work = Path(opts.work).resolve()

    def make(bin_dir, tag):
        tc = Toolchain(bin_dir, None)
        build = work / f"build-{tag}"
        driver = opts.driver or ("cl" if IS_WIN else "gnu")
        args = tc.cmake_args(driver) + list(opts.cmake_arg or [])

        def go():
            shutil.rmtree(build, ignore_errors=True)
            subprocess.run(["cmake", "-G", "Ninja", "-S", opts.src, "-B", str(build),
                            f"-DCMAKE_BUILD_TYPE={opts.config}", *args],
                           check=True, stdout=subprocess.DEVNULL)
            start = time.perf_counter()
            subprocess.run(["ninja", "-C", str(build), f"-j{opts.jobs}", *(opts.target or [])],
                           check=True, stdout=subprocess.DEVNULL)
            return time.perf_counter() - start
        return go

    ab(opts, make(opts.a, "a"), make(opts.b, "b"), f"clean build ({opts.config})", warmup=False)


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--a", required=True, help="bin dir of toolchain A (baseline)")
    p.add_argument("--b", required=True, help="bin dir of toolchain B (candidate)")
    p.add_argument("--name-a", default="stock")
    p.add_argument("--name-b", default="hyperopt")
    p.add_argument("--runs", type=int, default=5)
    p.add_argument("--jobs", type=int, default=os.cpu_count() or 8)
    sub = p.add_subparsers(dest="cmd", required=True)

    c = sub.add_parser("compile")
    c.add_argument("--cdb", required=True)
    c.add_argument("--orig-bin", required=True, help="bin dir that appears in the recorded commands")
    c.add_argument("--match", help="regex on the source path")
    c.add_argument("--limit", type=int, default=40)

    s = sub.add_parser("scan")
    s.add_argument("--cdb", required=True)
    s.add_argument("--orig-bin", help="rewrite the compiler path in the database too")
    s.add_argument("--format", default="make", choices=["make", "p1689", "experimental-full"])

    l = sub.add_parser("link")
    l.add_argument("--ninja-dir", required=True)
    l.add_argument("--target", required=True)
    l.add_argument("--orig-bin", required=True)

    b = sub.add_parser("build")
    b.add_argument("--src", required=True)
    b.add_argument("--work", default=str(Path(tempfile.gettempdir()) / "hy-bench"))
    b.add_argument("--config", default="Debug")
    b.add_argument("--driver", choices=["cl", "gnu"])
    b.add_argument("--cmake-arg", action="append")
    b.add_argument("--target", action="append")

    opts = p.parse_args()
    {"compile": cmd_compile, "scan": cmd_scan, "link": cmd_link, "build": cmd_build}[opts.cmd](opts)


if __name__ == "__main__":
    main()
