<#
.SYNOPSIS
  Build the hyperopt LLVM toolchain on Windows: mimalloc + PGO (+ optional CSPGO) + ThinLTO,
  for x86-64-v3. BOLT is ELF-only, so it is not available here.

.DESCRIPTION
  Stages (run in order; resume with -From, stop with -To):
    S0        Bootstrap clang/lld/compiler-rt with MSVC (cl.exe) from the latest Visual Studio.
    Mimalloc  Fetch the pinned mimalloc, build its static-override object with the S0 clang-cl (/MT).
    S1        IR-instrumented clang, lld, clang-scan-deps (S0 clang-cl + lld-link, mimalloc).
    Train     Run train/train.py with the S1 tools, merge the .profraw into hyperopt-ir.profdata.
    S1b       (-CSPGO only) Context-sensitive instrumented build using the IR profile + ThinLTO.
    TrainCS   (-CSPGO only) Train again, merge IR + CS profiles into hyperopt.profdata.
    S2        Final build: PGO + ThinLTO + mimalloc + -march, installed to -InstallDir.
    Verify    Smoke-test the installed toolchain.

.EXAMPLE
  pwsh -File hyperopt\build-windows.ps1
.EXAMPLE
  pwsh -File hyperopt\build-windows.ps1 -TrainProject C:\dev\myproj -From Train
.EXAMPLE
  pwsh -File hyperopt\build-windows.ps1 -CSPGO -WorkDir D:\b\hy
#>
[CmdletBinding()]
param(
  # Short path on purpose: LLVM builds hit MAX_PATH with deep work dirs.
  [string]$WorkDir = "C:\b\hy",
  [string]$InstallDir = "",
  [ValidateSet("S0", "Mimalloc", "S1", "Train", "S1b", "TrainCS", "S2", "Verify")]
  [string]$From = "S0",
  [ValidateSet("S0", "Mimalloc", "S1", "Train", "S1b", "TrainCS", "S2", "Verify")]
  [string]$To = "Verify",
  # Add a context-sensitive PGO round (about +1-3% speed, about +1.5h build).
  [switch]$CSPGO,
  # Your own CMake projects to use as training data (strongly recommended).
  [string[]]$TrainProject = @(),
  [string[]]$TrainProjectCMakeArg = @(),
  [ValidateSet("cl", "gnu")]
  [string]$TrainProjectDriver = "cl",
  [ValidateSet("full", "light")]
  [string]$Corpus = "full",
  [string]$March = "x86-64-v3",
  [ValidateSet("Thin", "Full")]
  [string]$Lto = "Thin",
  [int]$Jobs = [Environment]::ProcessorCount,
  [int]$LinkJobs = 2,
  # Extra mimalloc compile-time defaults, e.g. "MI_DEFAULT_ARENA_EAGER_COMMIT=1".
  [string]$MimallocDefines = ""
)

$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest

$Repo = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path
$Caches = Join-Path $PSScriptRoot "caches"

# --- versions -------------------------------------------------------------------
$V = @{}
foreach ($line in Get-Content (Join-Path $PSScriptRoot "versions.txt")) {
  $l = $line.Trim()
  if ($l -and -not $l.StartsWith("#") -and $l.Contains("=")) {
    $kv = $l.Split("=", 2)
    $V[$kv[0].Trim()] = $kv[1].Trim()
  }
}
if (-not $InstallDir) { $InstallDir = "C:\llvm-hyperopt\$($V['LLVM_VERSION'])" }

# --- layout ---------------------------------------------------------------------
$S0 = Join-Path $WorkDir "s0"
$S0Bin = Join-Path $S0 "bin"
$MiSrc = Join-Path $WorkDir "src\mimalloc"    # dir name must end in "mimalloc"
$MiBuild = Join-Path $MiSrc "build"
$MiObj = Join-Path $MiBuild "mimalloc.obj"
$S1 = Join-Path $WorkDir "s1"
$S1b = Join-Path $WorkDir "s1cs"
$S2 = Join-Path $WorkDir "s2"
$ProfIr = Join-Path $WorkDir "profiles\ir"
$ProfCs = Join-Path $WorkDir "profiles\cs"
$IrProfdata = Join-Path $WorkDir "hyperopt-ir.profdata"
$FinalProfdata = Join-Path $WorkDir "hyperopt.profdata"
$TrainWork = Join-Path $WorkDir "train"

# CMake-friendly path (forward slashes).
function ConvertTo-CMakePath([string]$Path) { return $Path.Replace("\", "/") }

# --- helpers --------------------------------------------------------------------
function Write-Stage([string]$Message) {
  Write-Host ""
  Write-Host "==== [$(Get-Date -Format HH:mm:ss)] $Message ====" -ForegroundColor Cyan
}

# Run a native program with an explicit argument array (no PowerShell parameter
# parsing of "-G", "-DFOO=..." etc.) and fail on a non-zero exit code.
function Invoke-Native([string]$Exe, [string[]]$ArgList = @()) {
  Write-Host "> $Exe $($ArgList -join ' ')" -ForegroundColor DarkGray
  & $Exe @ArgList
  if ($LASTEXITCODE -ne 0) { throw "'$Exe' failed with exit code $LASTEXITCODE" }
}

$StageOrder = @("S0", "Mimalloc", "S1", "Train", "S1b", "TrainCS", "S2", "Verify")
function Test-Stage([string]$Name) {
  $i = $StageOrder.IndexOf($Name)
  if ($i -lt $StageOrder.IndexOf($From) -or $i -gt $StageOrder.IndexOf($To)) { return $false }
  if (($Name -eq "S1b" -or $Name -eq "TrainCS") -and -not $CSPGO) { return $false }
  return $true
}

function Enter-DevShell {
  if ($env:VSCMD_VER -and $env:INCLUDE) {
    Write-Host "Using the current Visual Studio developer environment ($env:VSCMD_VER)."
    return
  }
  $vswhere = Join-Path ${env:ProgramFiles(x86)} "Microsoft Visual Studio\Installer\vswhere.exe"
  if (-not (Test-Path $vswhere)) { throw "vswhere.exe not found: install Visual Studio with the C++ workload" }
  $vs = & $vswhere -latest -prerelease -products * `
    -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
  if (-not $vs) { throw "No Visual Studio with the MSVC x64 tools found" }
  Import-Module (Join-Path $vs "Common7\Tools\Microsoft.VisualStudio.DevShell.dll")
  Enter-VsDevShell -VsInstallPath $vs -SkipAutomaticLocation -DevCmdArguments "-arch=x64 -host_arch=x64" | Out-Null
  Write-Host "Entered Visual Studio developer shell: $vs ($env:VSCMD_VER)"
}

function Remove-ForeignClang {
  # Keep any other clang/lld (C:\Program Files\LLVM, VS's bundled clang, ...) out
  # of PATH so nothing in the pipeline silently picks them up.
  $keep = $env:PATH.Split(";") | Where-Object {
    $_ -and -not (Test-Path (Join-Path $_ "clang-cl.exe")) -and -not (Test-Path (Join-Path $_ "lld-link.exe"))
  }
  $env:PATH = ($keep -join ";")
}

function Get-S0ToolArgs {
  return @(
    "-DCMAKE_C_COMPILER=$(ConvertTo-CMakePath "$S0Bin\clang-cl.exe")",
    "-DCMAKE_CXX_COMPILER=$(ConvertTo-CMakePath "$S0Bin\clang-cl.exe")",
    "-DCMAKE_LINKER=$(ConvertTo-CMakePath "$S0Bin\lld-link.exe")",
    "-DCMAKE_AR=$(ConvertTo-CMakePath "$S0Bin\llvm-lib.exe")"
  )
}

# -D inputs for the hyperopt caches; must come before -C on the command line.
function Get-StageInputArgs {
  return @(
    "-DHYPEROPT_MARCH=$March",
    "-DHYPEROPT_MIMALLOC_DIR=$(ConvertTo-CMakePath $MiSrc)",
    "-DHYPEROPT_MIMALLOC_OBJ=$(ConvertTo-CMakePath $MiObj)",
    "-DHYPEROPT_LINK_JOBS=$LinkJobs"
  )
}

function Invoke-Training([string]$ProfileDir, [string]$ToolsDir) {
  if (Test-Path $ProfileDir) { Remove-Item -Recurse -Force $ProfileDir }
  $trainArgs = @(
    "-I", (Join-Path $PSScriptRoot "train\train.py"),
    "--mode", "pgo",
    "--tools", $ToolsDir,
    "--aux-tools", $S0Bin,
    "--work", $TrainWork,
    "--profile-dir", $ProfileDir,
    "--corpus", $Corpus,
    "--jobs", "$Jobs",
    "--user-driver", $TrainProjectDriver
  )
  foreach ($p in $TrainProject) { $trainArgs += @("--project", $p) }
  foreach ($a in $TrainProjectCMakeArg) { $trainArgs += "--project-cmake-arg=$a" }
  Invoke-Native "python" $trainArgs
}

function Merge-Profiles([string]$Output, [string[]]$Inputs) {
  Invoke-Native (Join-Path $S0Bin "llvm-profdata.exe") (@("merge", "-output=$Output") + $Inputs)
  & (Join-Path $S0Bin "llvm-profdata.exe") show --detailed-summary $Output |
    Select-String -Pattern "Total functions|Maximum function count|Total number of blocks" |
    ForEach-Object { Write-Host "  $_" }
}

# --- start ----------------------------------------------------------------------
Write-Host "hyperopt LLVM $($V['LLVM_VERSION']): repo=$Repo work=$WorkDir install=$InstallDir march=$March lto=$Lto cspgo=$CSPGO"
New-Item -ItemType Directory -Force $WorkDir | Out-Null
Enter-DevShell
Remove-ForeignClang
foreach ($tool in @("cmake", "ninja", "python", "git", "cl")) {
  if (-not (Get-Command $tool -ErrorAction SilentlyContinue)) { throw "$tool not found in PATH" }
}

# --- S0: bootstrap with MSVC --------------------------------------------------------
if (Test-Stage "S0") {
  Write-Stage "S0: bootstrap clang/lld/compiler-rt with MSVC cl.exe"
  Invoke-Native "cmake" @(
    "-G", "Ninja", "-S", (ConvertTo-CMakePath "$Repo\llvm"), "-B", (ConvertTo-CMakePath $S0),
    "-C", (ConvertTo-CMakePath "$Caches\HyperOpt-Stage0.cmake"),
    "-DCMAKE_C_COMPILER=cl", "-DCMAKE_CXX_COMPILER=cl")
  Invoke-Native "ninja" @("-C", $S0, "-j$Jobs", "clang", "lld", "llvm-profdata", "llvm-lib", "llvm-ar",
    "llvm-rc", "llvm-nm", "llvm-objdump", "llvm-readobj", "runtimes")
}

# --- mimalloc -----------------------------------------------------------------------
if (Test-Stage "Mimalloc") {
  Write-Stage "mimalloc $($V['MIMALLOC_TAG']): static override object (/MT) built with S0 clang-cl"
  if (-not (Test-Path (Join-Path $MiSrc ".git"))) {
    New-Item -ItemType Directory -Force (Split-Path $MiSrc) | Out-Null
    Invoke-Native "git" @("clone", "--quiet", "--depth", "1", "--branch", $V['MIMALLOC_TAG'], $V['MIMALLOC_REPO'], $MiSrc)
  }
  $head = (git -C $MiSrc rev-parse HEAD).Trim()
  if ($head -ne $V['MIMALLOC_COMMIT']) {
    throw "mimalloc checkout is at $head, expected $($V['MIMALLOC_COMMIT']). Delete $MiSrc and rerun."
  }
  if (Test-Path $MiBuild) { Remove-Item -Recurse -Force $MiBuild }
  $miArgs = @(
    "-G", "Ninja", "-S", (ConvertTo-CMakePath $MiSrc), "-B", (ConvertTo-CMakePath $MiBuild),
    "-DCMAKE_BUILD_TYPE=Release",
    "-DCMAKE_MSVC_RUNTIME_LIBRARY=MultiThreaded",
    "-DCMAKE_C_FLAGS=-march=$March",
    "-DCMAKE_CXX_FLAGS=-march=$March",
    "-DMI_OVERRIDE=ON", "-DMI_BUILD_OBJECT=ON", "-DMI_BUILD_STATIC=ON",
    "-DMI_BUILD_SHARED=OFF", "-DMI_BUILD_TESTS=OFF", "-DMI_OPT_ARCH=OFF"
  ) + (Get-S0ToolArgs)
  if ($MimallocDefines) { $miArgs += "-DMI_EXTRA_CPPDEFS=$MimallocDefines" }
  Invoke-Native "cmake" $miArgs
  Invoke-Native "cmake" @("--build", $MiBuild)
  if (-not (Test-Path $MiObj)) { throw "mimalloc build did not produce $MiObj" }
}

# --- S1: instrumented -------------------------------------------------------------------
if (Test-Stage "S1") {
  Write-Stage "S1: IR-instrumented clang/lld/clang-scan-deps"
  if (Test-Path $S1) { Remove-Item -Recurse -Force $S1 }
  Invoke-Native "cmake" (@(
      "-G", "Ninja", "-S", (ConvertTo-CMakePath "$Repo\llvm"), "-B", (ConvertTo-CMakePath $S1),
      "-DLLVM_PROFILE_DATA_DIR=$ProfIr") + (Get-StageInputArgs) + @(
      "-C", (ConvertTo-CMakePath "$Caches\HyperOpt-Instrumented.cmake")) + (Get-S0ToolArgs))
  Invoke-Native "ninja" @("-C", $S1, "-j$Jobs", "clang", "lld", "clang-scan-deps")
}

# --- Train ----------------------------------------------------------------------------------
if (Test-Stage "Train") {
  Write-Stage "Train: run the corpus with the instrumented toolchain"
  Invoke-Training $ProfIr (Join-Path $S1 "bin")
  $raw = @(Get-ChildItem $ProfIr -Filter *.profraw | ForEach-Object { $_.FullName })
  Merge-Profiles $IrProfdata $raw
  Copy-Item -Force $IrProfdata $FinalProfdata
}

# --- S1b / TrainCS: context-sensitive PGO ---------------------------------------------------
if (Test-Stage "S1b") {
  Write-Stage "S1b: CS-instrumented build (IR profile + ThinLTO)"
  if (Test-Path $S1b) { Remove-Item -Recurse -Force $S1b }
  # lld-link is invoked directly (not through the clang driver), so the CS
  # instrumentation of the ThinLTO backends must be requested explicitly.
  $csPattern = ConvertTo-CMakePath "$ProfCs\%4m.profraw"
  Invoke-Native "cmake" (@(
      "-G", "Ninja", "-S", (ConvertTo-CMakePath "$Repo\llvm"), "-B", (ConvertTo-CMakePath $S1b),
      "-DLLVM_BUILD_INSTRUMENTED=CSIR",
      "-DLLVM_PROFDATA_FILE=$(ConvertTo-CMakePath $IrProfdata)",
      "-DLLVM_CSPROFILE_DATA_DIR=$ProfCs",
      "-DLLVM_ENABLE_LTO=Thin",
      "-DCMAKE_EXE_LINKER_FLAGS=/lto-cs-profile-generate /lto-cs-profile-file:$csPattern") +
    (Get-StageInputArgs) + @(
      "-C", (ConvertTo-CMakePath "$Caches\HyperOpt-Instrumented.cmake")) + (Get-S0ToolArgs))
  Invoke-Native "ninja" @("-C", $S1b, "-j$Jobs", "clang", "lld", "clang-scan-deps")
}
if (Test-Stage "TrainCS") {
  Write-Stage "TrainCS: run the corpus with the CS-instrumented toolchain"
  Invoke-Training $ProfCs (Join-Path $S1b "bin")
  $raw = @(Get-ChildItem $ProfCs -Filter *.profraw | ForEach-Object { $_.FullName })
  Merge-Profiles $FinalProfdata (@($IrProfdata) + $raw)
}

# --- S2: final -------------------------------------------------------------------------------
if (Test-Stage "S2") {
  Write-Stage "S2: final PGO + $Lto LTO build -> $InstallDir"
  if (-not (Test-Path $FinalProfdata)) { throw "Missing ${FinalProfdata}: run the Train stage first" }
  if (Test-Path $S2) { Remove-Item -Recurse -Force $S2 }
  $s2Args = @(
    "-G", "Ninja", "-S", (ConvertTo-CMakePath "$Repo\llvm"), "-B", (ConvertTo-CMakePath $S2),
    "-DHYPEROPT_PROFDATA=$(ConvertTo-CMakePath $FinalProfdata)",
    "-DHYPEROPT_LTO=$Lto",
    "-DCMAKE_INSTALL_PREFIX=$(ConvertTo-CMakePath $InstallDir)"
  ) + (Get-StageInputArgs)
  if ($CSPGO) {
    # Apply the context-sensitive part of the profile in the ThinLTO backends.
    $s2Args += "-DHYPEROPT_EXE_LDFLAGS_EXTRA=/lto-cs-profile-file:$(ConvertTo-CMakePath $FinalProfdata)"
  }
  $s2Args += @("-C", (ConvertTo-CMakePath "$Caches\HyperOpt-Final.cmake"))
  $s2Args += Get-S0ToolArgs
  Invoke-Native "cmake" $s2Args
  Invoke-Native "ninja" @("-C", $S2, "-j$Jobs", "install-distribution")
}

# --- Verify ----------------------------------------------------------------------------------
if (Test-Stage "Verify") {
  Write-Stage "Verify: smoke-test $InstallDir"
  $bin = Join-Path $InstallDir "bin"
  $ver = (& (Join-Path $bin "clang-cl.exe") --version) -join "`n"
  Write-Host $ver
  if ($ver -notmatch "\+alloc:mimalloc") { throw "clang-cl --version does not report +alloc:mimalloc" }
  $tmp = Join-Path $WorkDir "verify"
  New-Item -ItemType Directory -Force $tmp | Out-Null
  Set-Content -Path (Join-Path $tmp "hello.cpp") -Value @'
#include <cstdio>
#include <string>
#include <vector>
int main() { std::vector<std::string> v{"hyperopt", "ok"}; std::printf("%s %s\n", v[0].c_str(), v[1].c_str()); }
'@
  Invoke-Native (Join-Path $bin "clang-cl.exe") @("/nologo", "/O2", "/EHsc", "-fuse-ld=lld",
    (Join-Path $tmp "hello.cpp"), "/Fe$(Join-Path $tmp 'hello.exe')", "/Fo$(Join-Path $tmp 'hello.obj')")
  Invoke-Native (Join-Path $tmp "hello.exe")
  $prf = & (Join-Path $bin "llvm-objdump.exe") -h (Join-Path $bin "clang.exe") | Select-String "__llvm_prf|\.lprf"
  if ($prf) { throw "clang.exe still contains profile instrumentation sections" }
  Write-Host ""
  Write-Host "Done. Toolchain installed in $InstallDir" -ForegroundColor Green
  Write-Host "Use it: put $bin first in PATH, or configure CMake with"
  Write-Host "  -DCMAKE_C_COMPILER=$(ConvertTo-CMakePath "$bin\clang-cl.exe") -DCMAKE_CXX_COMPILER=$(ConvertTo-CMakePath "$bin\clang-cl.exe") -DCMAKE_LINKER=$(ConvertTo-CMakePath "$bin\lld-link.exe")"
}
