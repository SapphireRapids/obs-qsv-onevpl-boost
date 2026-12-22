#Requires -Version 5.1
<#
.SYNOPSIS
  One-time setup of the local Windows build environment for obs-qsv-onevpl.

.DESCRIPTION
  Downloads all build-environment files into <repo>\build-env and wires the
  plugin into an OBS Studio source tree via NTFS junctions, mirroring the CI
  workflow (.github/workflows/build-uhd700.yml):

    - OBS Studio <OBSVersion> source clone (shallow, with submodules)
      -> build-env\obs-studio
    - oneVPL <OneVPLVersion> source clone            -> build-env\libvpl
    - Intel MediaSDK api/include sparse clone        -> build-env\MediaSDK
    - FFmpeg headers moved from <repo>\log or cloned (release/8.1)
                                                     -> build-env\log\FFmpeg
    - junction build-env\obs-studio\plugins\obs-qsv-onevpl -> this repo
    - junction build-env\obs-studio\plugins\log            -> build-env\log
    - junction <repo>\libvpl -> build-env\libvpl
    - appends add_subdirectory(obs-qsv-onevpl) to OBS's plugins/CMakeLists.txt

  The first build (scripts\Build-Local.ps1) then automatically downloads the
  prebuilt OBS dependencies (obs-deps + Qt6) into build-env\obs-studio\.deps.
#>
[CmdletBinding()]
param(
  [string]$OBSVersion = "33.0.3",
  [string]$OneVPLVersion = "v2.17.0",
  [string]$FFmpegRef = "release/8.1",
  [string]$EnvDir = ""
)

# Pinned expectations for the default versions (OBS 33.0.3 / oneVPL v2.17.0)
$ExpectedObsCommit = "f2aa9ce69caa7239ef26660b5889de4f53d9880e"
$ExpectedVplVersion = ($OneVPLVersion -replace '^v', '')   # version.txt has no leading 'v'

$ErrorActionPreference = "Stop"
$RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path
if (-not $EnvDir) { $EnvDir = Join-Path $RepoRoot "build-env" }
$ObsDir      = Join-Path $EnvDir "obs-studio"
$LibVplDir   = Join-Path $EnvDir "libvpl"
$MediaSdkDir = Join-Path $EnvDir "MediaSDK"
$PluginName  = "obs-qsv-onevpl"

Write-Host "=== obs-qsv-onevpl local build environment setup ==="
Write-Host "Repo root : $RepoRoot"
Write-Host "Env dir   : $EnvDir"

# ---------------------------------------------------------------------------
# 1. Locate Visual Studio Build Tools and its bundled CMake
# ---------------------------------------------------------------------------
$vswhere = Join-Path ${env:ProgramFiles(x86)} "Microsoft Visual Studio\Installer\vswhere.exe"
if (-not (Test-Path $vswhere)) { throw "vswhere.exe not found; please install Visual Studio Build Tools." }

$vsPath = (& $vswhere -latest -products * -property installationPath | Select-Object -First 1)
if (-not $vsPath -or -not (Test-Path (Join-Path $vsPath "VC\Tools\MSVC"))) {
  throw "No Visual Studio instance with MSVC found. Install 'Visual Studio Build Tools' with the C++ workload."
}

$cmake = $null
try {
  $cmake = (& $vswhere -latest -products * -find "Common7/IDE/CommonExtensions/Microsoft/CMake/CMake/bin/cmake.exe" |
            Select-Object -First 1)
} catch { $cmake = $null }
if (-not $cmake -or -not (Test-Path $cmake)) {
  $cmd = Get-Command cmake.exe -ErrorAction SilentlyContinue
  if ($cmd) { $cmake = $cmd.Source }
}
if (-not $cmake -or -not (Test-Path $cmake)) {
  throw "CMake not found (neither VS-bundled nor on PATH)."
}
Write-Host ("VS path    : {0}" -f $vsPath)
Write-Host ("CMake      : {0}" -f $cmake)

# ---------------------------------------------------------------------------
# 2. Sanity checks
# ---------------------------------------------------------------------------
$sdkDir = Join-Path ${env:ProgramFiles(x86)} "Windows Kits\10\Include"
$hasSdk = $false
if (Test-Path $sdkDir) {
  $hasSdk = ((Get-ChildItem $sdkDir -Directory | Where-Object { $_.Name -like "10.0.26100*" }).Count -gt 0)
}
if (-not $hasSdk) {
  Write-Warning "Windows SDK 10.0.26100 not found; the OBS windows-x64 preset requires it."
}

# ---------------------------------------------------------------------------
# 3. Clones (idempotent: existing clones are reused)
#
# All git invocations pass -c core.longpaths=true.  With LongPathsEnabled=0
# (this machine), the nested OBS submodule gitdir
#   <env>\obs-studio\.git\modules\plugins\win-dshow\libdshowcapture\modules\
#     external\capture-device-support\objects\pack\pack-<sha>.keep
# is 267 characters long, which exceeds MAX_PATH and makes index-pack fail
# with "cannot write keep file ... Filename too long".  core.longpaths lets
# Git for Windows use the long-path APIs for these paths.
# ---------------------------------------------------------------------------
function Ensure-GitClone {
  param(
    [string]$Url,
    [string]$Dir,
    [string]$Ref,
    [string[]]$CloneArgs = @(),
    [switch]$Submodules,
    [int]$Attempts = 3,
    [int]$RetryDelaySec = 10
  )
  if (Test-Path (Join-Path $Dir ".git")) {
    Write-Host ("[skip] already cloned: {0}" -f $Dir)
  } else {
    $ok = $false
    for ($i = 1; $i -le $Attempts; $i++) {
      Write-Host ("[clone] {0} ({1}) -> {2} (attempt {3}/{4})" -f $Url, $Ref, $Dir, $i, $Attempts)
      & git -c core.longpaths=true clone @CloneArgs --branch $Ref $Url $Dir
      if ($LASTEXITCODE -eq 0) { $ok = $true; break }
      Write-Warning ("git clone failed for {0} (exit {1}); removing partial clone and retrying" -f $Url, $LASTEXITCODE)
      if (Test-Path -LiteralPath $Dir) {
        Remove-Item -LiteralPath $Dir -Recurse -Force -ErrorAction SilentlyContinue
      }
      if ($i -lt $Attempts) { Start-Sleep -Seconds $RetryDelaySec }
    }
    if (-not $ok) { throw "git clone failed for $Url after $Attempts attempts" }
  }
  if ($Submodules) {
    $subOk = $false
    for ($i = 1; $i -le 2; $i++) {
      Write-Host ("[submodules] updating (depth 1): {0} (attempt {1}/2)" -f $Dir, $i)
      & git -c core.longpaths=true -C $Dir submodule update --init --recursive --depth 1
      if ($LASTEXITCODE -eq 0) { $subOk = $true; break }
      Write-Warning ("git submodule update failed for {0} (exit {1})" -f $Dir, $LASTEXITCODE)
      if ($i -lt 2) { Start-Sleep -Seconds $RetryDelaySec }
    }
    if (-not $subOk) { throw "git submodule update failed for $Dir" }
  }
}

New-Item -ItemType Directory -Force -Path $EnvDir | Out-Null

Ensure-GitClone -Url "https://github.com/obsproject/obs-studio.git" -Dir $ObsDir -Ref $OBSVersion `
  -CloneArgs @("--depth", "1", "--recurse-submodules", "--shallow-submodules") -Submodules

# Persist core.longpaths in the clone (and every submodule) so later git
# commands inside build-env\obs-studio (e.g. status / submodule status) also
# handle the nested capture-device-support gitdir (267-char pack paths).
& git -c core.longpaths=true -C $ObsDir config core.longpaths true
if ($LASTEXITCODE -ne 0) { Write-Warning "Failed to set core.longpaths=true in $ObsDir" }
& git -c core.longpaths=true -C $ObsDir submodule foreach --recursive "git -c core.longpaths=true config core.longpaths true" | Out-Null
if ($LASTEXITCODE -ne 0) { Write-Warning "Failed to set core.longpaths=true in OBS submodules" }

# Post-clone assertions: Ensure-GitClone skips trees that already have a .git
# directory, so guard against a stale tree left over from another OBS version.
$obsHead = (& git -C $ObsDir rev-parse HEAD 2>$null | Select-Object -First 1)
if ($OBSVersion -eq "33.0.3" -and $obsHead -ne $ExpectedObsCommit) {
  throw ("OBS source at '{0}' is at commit '{1}', expected {2} for tag {3}. Delete '{4}' and re-run setup." -f `
    $ObsDir, $obsHead, $ExpectedObsCommit, $OBSVersion, $EnvDir)
}
$obsSubmoduleFiles = @(
  "plugins\obs-browser\CMakeLists.txt",
  "plugins\obs-websocket\CMakeLists.txt",
  "deps\libdshowcapture\src\CMakeLists.txt"
)
foreach ($rel in $obsSubmoduleFiles) {
  if (-not (Test-Path (Join-Path $ObsDir $rel))) {
    throw ("OBS submodule file missing: '{0}'. Delete '{1}' and re-run setup." -f (Join-Path $ObsDir $rel), $EnvDir)
  }
}
Write-Host ("[verify] OBS {0} @ {1} (submodule files present)" -f $OBSVersion, $obsHead)

# oneVPL: skip when version.txt already matches, otherwise clone with retries
# and fall back to the source tarball.
$vplVersionFile = Join-Path $LibVplDir "version.txt"
$vplHave = $false
if (Test-Path -LiteralPath $vplVersionFile) {
  $vplVer = (Get-Content -LiteralPath $vplVersionFile -Raw).Trim()
  if ($vplVer -eq $ExpectedVplVersion) {
    Write-Host ("[skip] oneVPL {0} already present: {1}" -f $vplVer, $LibVplDir)
    $vplHave = $true
  } else {
    Write-Warning ("oneVPL at '{0}' reports version '{1}', expected '{2}'; re-fetching" -f $LibVplDir, $vplVer, $ExpectedVplVersion)
    Remove-Item -LiteralPath $LibVplDir -Recurse -Force
  }
}
if (-not $vplHave) {
  if (Test-Path -LiteralPath $LibVplDir) {
    Remove-Item -LiteralPath $LibVplDir -Recurse -Force
  }
  $vplUrl = "https://github.com/intel/libvpl.git"
  $vplCloned = $false
  for ($i = 1; $i -le 3; $i++) {
    Write-Host ("[clone] {0} ({1}) -> {2} (attempt {3}/3)" -f $vplUrl, $OneVPLVersion, $LibVplDir, $i)
    & git -c core.longpaths=true clone --depth 1 --branch $OneVPLVersion $vplUrl $LibVplDir
    if ($LASTEXITCODE -eq 0 -and (Test-Path -LiteralPath $vplVersionFile)) { $vplCloned = $true; break }
    Write-Warning ("git clone failed for oneVPL (exit {0}); removing partial clone and retrying" -f $LASTEXITCODE)
    if (Test-Path -LiteralPath $LibVplDir) {
      Remove-Item -LiteralPath $LibVplDir -Recurse -Force -ErrorAction SilentlyContinue
    }
    if ($i -lt 3) { Start-Sleep -Seconds 10 }
  }
  if (-not $vplCloned) {
    Write-Warning "git clone failed for oneVPL after 3 attempts; falling back to source tarball"
    $vplTarUrl = "https://github.com/intel/libvpl/archive/refs/tags/$OneVPLVersion.tar.gz"
    $vplTar = Join-Path $EnvDir "libvpl.tar.gz"
    $vplExtract = Join-Path $EnvDir "_libvpl_extract"
    if (Test-Path -LiteralPath $vplTar) { Remove-Item -LiteralPath $vplTar -Force -ErrorAction SilentlyContinue }
    if (Test-Path -LiteralPath $vplExtract) { Remove-Item -LiteralPath $vplExtract -Recurse -Force -ErrorAction SilentlyContinue }
    & curl.exe -L --retry 5 --retry-delay 3 --connect-timeout 30 -o $vplTar $vplTarUrl
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $vplTar)) {
      throw "oneVPL tarball download failed: $vplTarUrl"
    }
    New-Item -ItemType Directory -Force -Path $vplExtract | Out-Null
    & tar.exe -xf $vplTar -C $vplExtract
    if ($LASTEXITCODE -ne 0) { throw "oneVPL tarball extraction failed: $vplTar" }
    $vplRoot = Get-ChildItem -LiteralPath $vplExtract -Directory | Select-Object -First 1
    if (-not $vplRoot) { throw "oneVPL tarball contained no directory: $vplTar" }
    Move-Item -LiteralPath $vplRoot.FullName -Destination $LibVplDir
    Remove-Item -LiteralPath $vplTar -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $vplExtract -Recurse -Force -ErrorAction SilentlyContinue
  }
  if (-not (Test-Path -LiteralPath $vplVersionFile)) { throw "oneVPL version.txt missing at $vplVersionFile" }
  $vplVer = (Get-Content -LiteralPath $vplVersionFile -Raw).Trim()
  if ($vplVer -ne $ExpectedVplVersion) {
    throw ("oneVPL at '{0}' reports version '{1}', expected '{2}'. Delete '{3}' and re-run setup." -f `
      $LibVplDir, $vplVer, $ExpectedVplVersion, $EnvDir)
  }
  Write-Host ("[verify] oneVPL {0} ready at {1}" -f $vplVer, $LibVplDir)
}

# Intel MediaSDK: only api/include is needed (flat mfx*.h headers consumed via
# MEDIASDK_INCLUDE_DIR by libvpl-private).  Sparse clone with tarball fallback.
$mediaSdkInclude = Join-Path $MediaSdkDir "api\include"
if (Test-Path -LiteralPath $mediaSdkInclude) {
  Write-Host ("[skip] MediaSDK api/include present: {0}" -f $mediaSdkInclude)
} else {
  $sdkCloned = $false
  if (Test-Path (Join-Path $MediaSdkDir ".git")) {
    Write-Host ("[sparse] MediaSDK already cloned: {0}" -f $MediaSdkDir)
    $sdkCloned = $true
  } else {
    Write-Host "[clone] https://github.com/Intel-Media-SDK/MediaSDK.git (sparse: api/include)"
    & git -c core.longpaths=true clone --depth 1 --filter=blob:none --sparse https://github.com/Intel-Media-SDK/MediaSDK.git $MediaSdkDir
    if ($LASTEXITCODE -eq 0 -and (Test-Path (Join-Path $MediaSdkDir ".git"))) {
      $sdkCloned = $true
    } else {
      Write-Warning ("git clone failed for MediaSDK (exit {0}); falling back to source tarball" -f $LASTEXITCODE)
      if (Test-Path -LiteralPath $MediaSdkDir) {
        Remove-Item -LiteralPath $MediaSdkDir -Recurse -Force -ErrorAction SilentlyContinue
      }
    }
  }
  if ($sdkCloned -and -not (Test-Path -LiteralPath $mediaSdkInclude)) {
    & git -c core.longpaths=true -C $MediaSdkDir sparse-checkout set api/include
    if ($LASTEXITCODE -ne 0) {
      Write-Warning ("git sparse-checkout failed for MediaSDK (exit {0}); falling back to source tarball" -f $LASTEXITCODE)
    }
  }
  if (-not (Test-Path -LiteralPath $mediaSdkInclude)) {
    Write-Host "[fallback] downloading MediaSDK master tarball (api/include only)"
    $sdkTarUrl = "https://github.com/Intel-Media-SDK/MediaSDK/archive/refs/heads/master.tar.gz"
    $sdkTar = Join-Path $EnvDir "MediaSDK.tar.gz"
    $sdkExtract = Join-Path $EnvDir "_mediasdk_extract"
    if (Test-Path -LiteralPath $sdkTar) { Remove-Item -LiteralPath $sdkTar -Force -ErrorAction SilentlyContinue }
    if (Test-Path -LiteralPath $sdkExtract) { Remove-Item -LiteralPath $sdkExtract -Recurse -Force -ErrorAction SilentlyContinue }
    & curl.exe -L --retry 5 --retry-delay 3 --connect-timeout 30 -o $sdkTar $sdkTarUrl
    if ($LASTEXITCODE -eq 0 -and (Test-Path -LiteralPath $sdkTar)) {
      New-Item -ItemType Directory -Force -Path $sdkExtract | Out-Null
      & tar.exe -xf $sdkTar -C $sdkExtract
      if ($LASTEXITCODE -eq 0) {
        $sdkRoot = Get-ChildItem -LiteralPath $sdkExtract -Directory | Select-Object -First 1
        if ($sdkRoot -and (Test-Path (Join-Path $sdkRoot.FullName "api\include"))) {
          New-Item -ItemType Directory -Force -Path $mediaSdkInclude | Out-Null
          Copy-Item -Path (Join-Path $sdkRoot.FullName "api\include\*") -Destination $mediaSdkInclude -Recurse -Force
        }
      }
    }
    Remove-Item -LiteralPath $sdkTar -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $sdkExtract -Recurse -Force -ErrorAction SilentlyContinue
  }
}
if (-not (Test-Path -LiteralPath $mediaSdkInclude)) {
  throw "MediaSDK api/include missing after sparse checkout and tarball fallback"
}

# ---------------------------------------------------------------------------
# 4. FFmpeg headers (referenced by the plugin as ../log/FFmpeg)
#    Migrated from the old <repo>\log location when present, otherwise cloned.
#    Default ref: release/8.1 - matches the FFmpeg 8.x runtime shipped in the
#    OBS 33 prebuilt deps (obs-deps 2026-10-23) that libobs links against.
# ---------------------------------------------------------------------------
$EnvLogDir = Join-Path $EnvDir "log"
if ((Test-Path (Join-Path $RepoRoot "log\FFmpeg")) -and -not (Test-Path (Join-Path $EnvLogDir "FFmpeg"))) {
  Write-Host "[migrate] moving log\FFmpeg into build-env\log\FFmpeg ..."
  New-Item -ItemType Directory -Force -Path $EnvLogDir | Out-Null
  Move-Item (Join-Path $RepoRoot "log\FFmpeg") (Join-Path $EnvLogDir "FFmpeg")
}
$FFmpegDir = Join-Path $EnvLogDir "FFmpeg"
if (Test-Path $FFmpegDir) {
  Write-Host ("[skip] FFmpeg headers present: {0}" -f $FFmpegDir)
} else {
  New-Item -ItemType Directory -Force -Path $EnvLogDir | Out-Null
  $ffCloned = $false
  for ($i = 1; $i -le 3; $i++) {
    Write-Host ("[clone] https://github.com/FFmpeg/FFmpeg.git ({0}) -> {1} (attempt {2}/3)" -f $FFmpegRef, $FFmpegDir, $i)
    & git -c core.longpaths=true clone --depth 1 --branch $FFmpegRef https://github.com/FFmpeg/FFmpeg.git $FFmpegDir
    if ($LASTEXITCODE -eq 0) { $ffCloned = $true; break }
    Write-Warning ("git clone failed for FFmpeg (exit {0}); removing partial clone and retrying" -f $LASTEXITCODE)
    if (Test-Path -LiteralPath $FFmpegDir) {
      Remove-Item -LiteralPath $FFmpegDir -Recurse -Force -ErrorAction SilentlyContinue
    }
    if ($i -lt 3) { Start-Sleep -Seconds 10 }
  }
  if (-not $ffCloned) {
    Write-Warning "git clone failed for FFmpeg after 3 attempts; falling back to source tarball"
    $ffTarUrl = "https://github.com/FFmpeg/FFmpeg/archive/refs/heads/$FFmpegRef.tar.gz"
    $ffTar = Join-Path $EnvLogDir ("FFmpeg-" + ($FFmpegRef -replace '/', '-') + ".tar.gz")
    $ffExtract = Join-Path $EnvLogDir "_ffmpeg_extract"
    if (Test-Path -LiteralPath $ffTar) { Remove-Item -LiteralPath $ffTar -Force -ErrorAction SilentlyContinue }
    if (Test-Path -LiteralPath $ffExtract) { Remove-Item -LiteralPath $ffExtract -Recurse -Force -ErrorAction SilentlyContinue }
    & curl.exe -L --retry 5 --retry-delay 3 --connect-timeout 30 -o $ffTar $ffTarUrl
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $ffTar)) {
      throw ("FFmpeg tarball download failed: {0}. The FFmpeg headers are required to " -f $ffTarUrl) +
        "compile the reencoder sources (see obs-qsvonevpl\CMakeLists.txt ../log/FFmpeg)."
    }
    New-Item -ItemType Directory -Force -Path $ffExtract | Out-Null
    & tar.exe -xf $ffTar -C $ffExtract
    if ($LASTEXITCODE -ne 0) { throw "FFmpeg tarball extraction failed: $ffTar" }
    $ffRoot = Get-ChildItem -LiteralPath $ffExtract -Directory | Select-Object -First 1
    if (-not $ffRoot) { throw "FFmpeg tarball contained no directory: $ffTar" }
    Move-Item -LiteralPath $ffRoot.FullName -Destination $FFmpegDir
    Remove-Item -LiteralPath $ffTar -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $ffExtract -Recurse -Force -ErrorAction SilentlyContinue
  }
}

# ---------------------------------------------------------------------------
# 4b. Best-effort prefetch of the OBS prebuilt dependencies into
#     <obs-studio>\.deps.  OBS's buildspec_common.cmake downloads these with
#     file(DOWNLOAD ... EXPECTED_HASH ...) without retries and fails the
#     configure on any network error; a file that already exists with the
#     expected SHA256 is reused (download skipped) and simply extracted.
#
#     The direct GitHub release-asset endpoint can be extremely slow from
#     this network (observed ~26 KB/s, which made the prefetch run for
#     hours), so mirror prefixes are tried first and the direct URL last.
#     Downloads are resumable (.tmp kept between runs), each file has a
#     wall-clock budget, and transfers slower than 100 KB/s for 25 s are
#     aborted so a bad source cannot stall setup.  Failures only emit
#     warnings - the build can still fetch the files itself.
# ---------------------------------------------------------------------------
try {
  $prevEap = $ErrorActionPreference
  $ErrorActionPreference = "Continue"
  $depsDir = Join-Path $ObsDir ".deps"
  $directDepsPrefix = "https://github.com/obsproject/obs-deps/releases/download/2026-10-23/"
  $depsMirrors = @(
    ("https://ghfast.top/" + $directDepsPrefix),
    ("https://gh-proxy.com/" + $directDepsPrefix),
    $directDepsPrefix
  )
  $depsFiles = @(
    @{ Name = "windows-deps-2026-10-23-x64.zip";     Size = 66897084;  Sha256 = "7508972a867a0ef68c26cd8bdba61fd999edd0a92fa9eb9585774de9bf51bfbe"; BudgetSec = 240 },
    @{ Name = "windows-deps-qt6-2026-10-23-x64.zip"; Size = 260799796; Sha256 = "78cd7a138464bb6edcdd3b85fcd63a5a7c69e369629963f3bc395bab74fb3f47"; BudgetSec = 720 }
  )
  foreach ($f in $depsFiles) {
    $depTarget = Join-Path $depsDir $f.Name
    if (Test-Path -LiteralPath $depTarget) {
      $existingSize = (Get-Item -LiteralPath $depTarget).Length
      $existingHash = (Get-FileHash -LiteralPath $depTarget -Algorithm SHA256).Hash.ToLowerInvariant()
      if ($existingSize -eq $f.Size -and $existingHash -eq $f.Sha256) {
        Write-Host ("[skip] OBS dep already prefetched: {0}" -f $f.Name)
        continue
      }
      Write-Warning ("Existing {0} does not match expected size/SHA256; re-downloading" -f $f.Name)
      Remove-Item -LiteralPath $depTarget -Force -ErrorAction SilentlyContinue
    }
    New-Item -ItemType Directory -Force -Path $depsDir | Out-Null
    $depTmp = "$depTarget.tmp"

    # Resume an existing partial download; if it is already complete and
    # valid (e.g. an earlier run finished but was interrupted before the
    # rename), promote it without touching the network.
    if (Test-Path -LiteralPath $depTmp) {
      $tmpSize = (Get-Item -LiteralPath $depTmp).Length
      if ($tmpSize -eq $f.Size) {
        $tmpHash = (Get-FileHash -LiteralPath $depTmp -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($tmpHash -eq $f.Sha256) {
          Move-Item -LiteralPath $depTmp -Destination $depTarget -Force
          Write-Host ("[deps] verified {0} (from existing partial download)" -f $f.Name)
          continue
        }
        Remove-Item -LiteralPath $depTmp -Force -ErrorAction SilentlyContinue
      } elseif ($tmpSize -gt $f.Size) {
        Remove-Item -LiteralPath $depTmp -Force -ErrorAction SilentlyContinue
      } else {
        Write-Host ("[deps] resuming {0} from {1}/{2} bytes" -f $f.Name, $tmpSize, $f.Size)
      }
    }

    $fileDeadline = (Get-Date).AddSeconds($f.BudgetSec)
    $verified = $false
    foreach ($prefix in $depsMirrors) {
      $remaining = [int]($fileDeadline - (Get-Date)).TotalSeconds
      if ($remaining -lt 15) {
        Write-Warning ("[deps] time budget exhausted for {0}; skipping remaining sources" -f $f.Name)
        break
      }
      $url = $prefix + $f.Name
      $sourceLabel = $prefix -replace '^https?://', '' -replace '/+$', ''
      Write-Host ("[deps] downloading {0} via {1} (budget {2}s) ..." -f $f.Name, $sourceLabel, $remaining)
      & curl.exe -L --silent --show-error --retry 2 --retry-delay 3 --connect-timeout 20 `
        --max-time $remaining --speed-limit 100000 --speed-time 25 -C - -o $depTmp $url
      $curlExit = $LASTEXITCODE
      if (Test-Path -LiteralPath $depTmp) {
        $gotSize = (Get-Item -LiteralPath $depTmp).Length
        if ($gotSize -eq $f.Size) {
          $gotHash = (Get-FileHash -LiteralPath $depTmp -Algorithm SHA256).Hash.ToLowerInvariant()
          if ($gotHash -eq $f.Sha256) {
            Move-Item -LiteralPath $depTmp -Destination $depTarget -Force
            Write-Host ("[deps] verified {0}" -f $f.Name)
            $verified = $true
            break
          }
          Write-Warning ("{0} from {1} failed SHA256 verification (got {2}); discarding it" -f $f.Name, $sourceLabel, $gotHash)
          Remove-Item -LiteralPath $depTmp -Force -ErrorAction SilentlyContinue
        } else {
          Write-Warning ("{0} from {1} incomplete (curl exit {2}, {3}/{4} bytes); trying next source" -f `
            $f.Name, $sourceLabel, $curlExit, $gotSize, $f.Size)
        }
      } else {
        Write-Warning ("curl failed for {0} via {1} (exit {2}); trying next source" -f $f.Name, $sourceLabel, $curlExit)
      }
    }
    if (-not $verified) {
      Write-Warning ("OBS dependency {0} was not prefetched. The build will try to download it itself; alternatively place it manually in {1} and re-run." -f $f.Name, $depsDir)
    }
  }
} catch {
  Write-Warning ("OBS dependency prefetch skipped: {0}" -f $_.Exception.Message)
} finally {
  $ErrorActionPreference = $prevEap
}

# ---------------------------------------------------------------------------
# 5. Junctions (existing junctions are always re-created so the target is
#    guaranteed to be up to date)
# ---------------------------------------------------------------------------
function Ensure-Junction {
  param([string]$Link, [string]$Target)
  if (Test-Path -LiteralPath $Link) {
    $item = Get-Item -LiteralPath $Link -Force
    if ($item.LinkType -ne "Junction") {
      throw "Path exists and is NOT a junction, refusing to touch it: $Link"
    }
    & cmd /c rmdir "$($item.FullName)" 2>$null
    if (Test-Path -LiteralPath $Link) {
      throw "Failed to remove existing junction: $Link"
    }
    Write-Host ("[relink] {0} -> {1}" -f $Link, $Target)
  } else {
    Write-Host ("[junction] {0} -> {1}" -f $Link, $Target)
  }
  try {
    New-Item -ItemType Junction -Path $Link -Value $Target -ErrorAction Stop | Out-Null
  } catch {
    throw "Failed to create junction '$Link' -> '$Target': $($_.Exception.Message)"
  }
}

Ensure-Junction -Link (Join-Path $ObsDir "plugins\$PluginName") -Target $RepoRoot
Ensure-Junction -Link (Join-Path $ObsDir "plugins\log")          -Target $EnvLogDir
Ensure-Junction -Link (Join-Path $RepoRoot "libvpl")             -Target $LibVplDir

# ---------------------------------------------------------------------------
# 6. Register the plugin in OBS's plugins/CMakeLists.txt (same as CI)
# ---------------------------------------------------------------------------
$line = "add_subdirectory($PluginName)"
$obsPluginsCmake = Join-Path $ObsDir "plugins\CMakeLists.txt"
if (-not (Test-Path $obsPluginsCmake)) { throw "OBS plugins/CMakeLists.txt not found at $obsPluginsCmake" }
if (-not (Select-String -Path $obsPluginsCmake -Pattern $line -SimpleMatch -Quiet)) {
  Add-Content -Path $obsPluginsCmake -Value $line -Encoding ASCII
  Write-Host "[patch] added '$line' to $obsPluginsCmake"
} else {
  Write-Host "[skip] OBS plugins/CMakeLists.txt already patched"
}

# ---------------------------------------------------------------------------
# 7. Done
# ---------------------------------------------------------------------------
Write-Host ""
Write-Host "Setup complete. Build with:"
Write-Host "  powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Build-Local.ps1"
Write-Host "Add -UHD600 to also build the UHD600 variant."
Write-Host "The first build downloads the OBS prebuilt deps (obs-deps / Qt6) into"
Write-Host "  $ObsDir\.deps"
