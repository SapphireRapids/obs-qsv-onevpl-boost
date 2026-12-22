#Requires -Version 5.1
<#
.SYNOPSIS
  Configure, build and package obs-qsvonevpl.dll locally (mirrors CI build-uhd700.yml).

.EXAMPLE
  powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Build-Local.ps1
  powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Build-Local.ps1 -UHD600
  powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Build-Local.ps1 -NoConfigure
#>
[CmdletBinding()]
param(
  [switch]$UHD600,         # also build the obs-qsvonevpl-uhd600 variant
  [switch]$NoConfigure,    # skip the cmake configure step
  [string]$Configuration = "Release",
  [string]$EnvDir = "",
  [string]$Toolset = ""    # override the MSVC toolset (e.g. "v145,version=14.52"); default: auto
)

$ErrorActionPreference = "Stop"
$RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path
if (-not $EnvDir) { $EnvDir = Join-Path $RepoRoot "build-env" }
$ObsDir = Join-Path $EnvDir "obs-studio"
$PluginDir = "obs-qsv-onevpl"   # source dir name under obs-studio/plugins
$TargetName = "obs-qsvonevpl"   # cmake target name / output dll name

# ---------------------------------------------------------------------------
# 1. Locate CMake (VS-bundled first, then PATH)
# ---------------------------------------------------------------------------
$vswhere = Join-Path ${env:ProgramFiles(x86)} "Microsoft Visual Studio\Installer\vswhere.exe"
$cmake = $null
if (Test-Path $vswhere) {
  try {
    $cmake = (& $vswhere -latest -products * -find "Common7/IDE/CommonExtensions/Microsoft/CMake/CMake/bin/cmake.exe" |
              Select-Object -First 1)
  } catch { $cmake = $null }
}
if (-not $cmake -or -not (Test-Path $cmake)) {
  $cmd = Get-Command cmake.exe -ErrorAction SilentlyContinue
  if ($cmd) { $cmake = $cmd.Source }
}
if (-not $cmake -or -not (Test-Path $cmake)) { throw "CMake not found." }
Write-Host ("CMake      : {0}" -f $cmake)

# ---------------------------------------------------------------------------
# 1b. MSVC toolset selection
#     OBS 33.0.3's windows-x64 preset pins "toolset": "v143,version=14.44".
#     If that toolset is not installed (e.g. a VS install that only ships
#     MSVC 14.52 / v145), override the preset toolset with -T so MSBuild
#     does not fail with MSB8020.
# ---------------------------------------------------------------------------
$vsInstall = $null
if (Test-Path $vswhere) {
  $vsInstall = (& $vswhere -latest -products * -property installationPath | Select-Object -First 1)
}
$msvcVersions = @()
if ($vsInstall -and (Test-Path (Join-Path $vsInstall "VC\Tools\MSVC"))) {
  $msvcVersions = @(Get-ChildItem (Join-Path $vsInstall "VC\Tools\MSVC") -Directory -ErrorAction SilentlyContinue |
                    Select-Object -ExpandProperty Name)
}
$presetToolset = "v143,version=14.44"
$toolsetOverride = ""
$expectedToolset = $presetToolset
if ($Toolset) {
  $toolsetOverride = $Toolset
  $expectedToolset = $Toolset
} elseif ($msvcVersions | Where-Object { $_ -like "14.44.*" }) {
  $toolsetOverride = ""            # preset toolset v143/14.44 is available
} elseif ($msvcVersions | Where-Object { $_ -like "14.52.*" }) {
  $toolsetOverride = "v145,version=14.52"
  $expectedToolset = $toolsetOverride
} else {
  $installedList = if ($msvcVersions.Count) { $msvcVersions -join ", " } else { "<none>" }
  throw ("No supported MSVC toolset found under '{0}'. Installed versions: {1}. Install MSVC v143 14.44 (OBS 33.0.3 preset) or pass -Toolset <toolset>." -f (Join-Path $vsInstall "VC\Tools\MSVC"), $installedList)
}
if ($toolsetOverride) {
  Write-Host ("Toolset    : {0} (override; OBS preset expects {1})" -f $toolsetOverride, $presetToolset)
} else {
  Write-Host ("Toolset    : {0} (OBS preset default)" -f $presetToolset)
}

# CMake refuses to reconfigure when the cached generator toolset differs from
# the requested one (e.g. after an earlier configure that failed with MSB8020
# and left a v143 cache behind).  Drop only the cache + CMakeFiles, keeping
# the rest of build_x64 for incremental builds.
function Test-ToolsetMatch {
  param([string]$Cached, [string]$Expected)
  if (-not $Cached) { return $false }
  $c = $Cached.Trim()
  if ($c -ieq $Expected) { return $true }
  $cParts = $c -split ","
  $eParts = $Expected -split ","
  if ($cParts[0] -ine $eParts[0]) { return $false }
  if ($eParts.Count -ge 2 -and $cParts.Count -ge 2) { return ($cParts[1] -ieq $eParts[1]) }
  # cached value has no version component: CMake resolved it to the toolset default
  return ($cParts.Count -lt 2)
}

if (-not (Test-Path (Join-Path $ObsDir "plugins\$PluginDir"))) {
  throw "Build environment not found under '$ObsDir'. Run scripts\Setup-Local-Build.ps1 first."
}

# ---------------------------------------------------------------------------
# 2. FFmpeg header change detection
#    MSBuild misses wholesale FFmpeg header replacements behind the
#    plugins\log junction, so fingerprint the header tree and force a plugin
#    recompile whenever it changed.
# ---------------------------------------------------------------------------
$buildDir = Join-Path $ObsDir "build_x64"
$FFmpegDir = Join-Path $EnvDir "log\FFmpeg"
$stampFile = Join-Path $buildDir ".ffmpeg-headers.stamp"

function Get-FFmpegFingerprint {
  param([string]$Dir)
  if (-not (Test-Path $Dir)) { return "missing" }
  $parts = @()
  $prevEap = $ErrorActionPreference
  $ErrorActionPreference = "Continue"
  $head = & git -C $Dir rev-parse HEAD 2>$null
  $ErrorActionPreference = $prevEap
  if ($LASTEXITCODE -eq 0 -and $head) { $parts += "git:$head" }
  $releaseFile = Join-Path $Dir "RELEASE"
  if (Test-Path $releaseFile) {
    $parts += "release:" + (Get-Content $releaseFile -Raw).Trim()
  }
  if ($parts.Count -eq 0) {
    # non-git tree without a RELEASE file: fall back to newest header probe
    $probe = Get-ChildItem $Dir -Filter "*.h" -Recurse -ErrorAction SilentlyContinue |
             Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if ($probe) { $parts += ("t:{0}:{1}" -f $probe.LastWriteTimeUtc.Ticks, $probe.Length) }
  }
  if ($parts.Count -eq 0) { $parts += "unknown" }
  return ($parts -join "|")
}

$ffmpegNow = Get-FFmpegFingerprint -Dir $FFmpegDir
if ($ffmpegNow -eq "missing") {
  Write-Warning "FFmpeg headers not found at '$FFmpegDir' (run scripts\Setup-Local-Build.ps1 to clone them)."
}
$ffmpegPrev = $null
if (Test-Path $stampFile) {
  $ffmpegPrev = (Get-Content $stampFile -Raw).Trim()
}
if ($ffmpegPrev -and $ffmpegNow -ne "missing" -and $ffmpegNow -ne $ffmpegPrev) {
  Write-Host "[detect] FFmpeg headers changed ($ffmpegPrev -> $ffmpegNow); forcing plugin recompile"
  foreach ($t in @($TargetName, "$TargetName-uhd600")) {
    $objDir = Join-Path $buildDir "plugins\$PluginDir\$t\$t.dir"
    if (Test-Path $objDir) {
      Remove-Item $objDir -Recurse -Force
      Write-Host "[clean]  $objDir"
    }
  }
}

# ---------------------------------------------------------------------------
# 3. Configure + build (run inside the OBS source tree, like CI)
# ---------------------------------------------------------------------------
Push-Location $ObsDir
try {
  if (-not $NoConfigure) {
    # Drop a stale cache generated with a different toolset
    $cacheFile = Join-Path $buildDir "CMakeCache.txt"
    if (Test-Path -LiteralPath $cacheFile) {
      $cachedToolset = $null
      $cacheHit = Select-String -LiteralPath $cacheFile -Pattern '^CMAKE_GENERATOR_TOOLSET:INTERNAL=(.*)$' -ErrorAction SilentlyContinue |
                  Select-Object -First 1
      if ($cacheHit) { $cachedToolset = $cacheHit.Matches[0].Groups[1].Value.Trim() }
      if ($cachedToolset -and -not (Test-ToolsetMatch -Cached $cachedToolset -Expected $expectedToolset)) {
        Write-Host ("[cache] generator toolset mismatch (cache='{0}', expected='{1}'); removing CMakeCache.txt and CMakeFiles" -f `
          $cachedToolset, $expectedToolset)
        Remove-Item -LiteralPath $cacheFile -Force -ErrorAction SilentlyContinue
        $cmakeFilesDir = Join-Path $buildDir "CMakeFiles"
        if (Test-Path -LiteralPath $cmakeFilesDir) {
          Remove-Item -LiteralPath $cmakeFilesDir -Recurse -Force -ErrorAction SilentlyContinue
        }
      }
    }

    $mediaSdkInc = (Join-Path $EnvDir "MediaSDK\api\include") -replace "\\", "/"
    $uhd600Arg = "OFF"
    if ($UHD600) { $uhd600Arg = "ON" }
    $cmakeArgs = @("--preset", "windows-x64")
    if ($toolsetOverride) { $cmakeArgs += @("-T", $toolsetOverride) }
    $cmakeArgs += @(
      "-DMEDIASDK_INCLUDE_DIR=$mediaSdkInc",
      "-DENABLE_BROWSER=OFF",
      "-DQSV_UHD600_SUPPORT=$uhd600Arg"
    )
    Write-Host "=== Configure (preset windows-x64) ==="
    & $cmake @cmakeArgs
    if ($LASTEXITCODE -ne 0) { throw "CMake configure failed (exit $LASTEXITCODE)" }
  }

  Write-Host "=== Build obs-qsvonevpl ($Configuration) ==="
  & $cmake --build --preset windows-x64 --config $Configuration --target $TargetName --parallel
  if ($LASTEXITCODE -ne 0) { throw "Build failed for $TargetName" }

  if ($UHD600) {
    Write-Host "=== Build obs-qsvonevpl-uhd600 ($Configuration) ==="
    & $cmake --build --preset windows-x64 --config $Configuration --target "$TargetName-uhd600" --parallel
    if ($LASTEXITCODE -ne 0) { throw "Build failed for $TargetName-uhd600" }
  }

  # Record the FFmpeg fingerprint only after a successful build
  Set-Content -Path $stampFile -Value $ffmpegNow -Encoding ASCII
} finally { Pop-Location }

# ---------------------------------------------------------------------------
# 4. Package -> <repo>\release\<variant> (same layout as the CI artifact)
# ---------------------------------------------------------------------------

$targets = @()
$stdDir = Join-Path $buildDir "plugins\$PluginDir\$TargetName\$Configuration"
$stdDll = Join-Path $stdDir "$TargetName.dll"
if (Test-Path $stdDll) {
  $targets += [pscustomobject]@{ Variant = "uhd700"; Dll = $stdDll }
} else {
  Write-Warning "$TargetName.dll not found at expected path: $stdDll"
}

if ($UHD600) {
  # The uhd600 variant builds into the same directory as the std target but
  # with a distinct file name (CMakeLists OUTPUT_NAME "obs-qsvonevpl-uhd600")
  # so the two targets never clobber each other's DLL.  The packaging step
  # below renames it to obs-qsvonevpl.dll inside the package.
  $u600Dll = Join-Path $stdDir "$TargetName-uhd600.dll"
  if (Test-Path $u600Dll) {
    $targets += [pscustomobject]@{ Variant = "uhd600"; Dll = $u600Dll }
  } else {
    Write-Warning "$TargetName-uhd600 output not found at expected path: $u600Dll"
  }
}

if ($targets.Count -eq 0) {
  # Fallback: search the build tree once
  Write-Host "Searching build tree for $TargetName.dll ..."
  $hit = Get-ChildItem -Path $buildDir -Recurse -Filter "$TargetName.dll" -File -ErrorAction SilentlyContinue |
         Where-Object { $_.FullName -like "*\$Configuration\*" } | Select-Object -First 1
  if (-not $hit) {
    $hit = Get-ChildItem -Path $buildDir -Recurse -Filter "$TargetName.dll" -File -ErrorAction SilentlyContinue |
           Select-Object -First 1
  }
  if ($hit) { $targets += [pscustomobject]@{ Variant = "uhd700"; Dll = $hit.FullName } }
}
if ($targets.Count -eq 0) { throw "No $TargetName.dll produced under $buildDir" }

$localeSrc = Join-Path $RepoRoot "obs-qsvonevpl\data\locale"

# libvpl.dll is produced by the oneVPL sub-build; ship it alongside if present
$vplDll = Join-Path $buildDir "libvpl\$Configuration\libvpl.dll"
if (-not (Test-Path $vplDll)) {
  $hit = Get-ChildItem -Path $buildDir -Recurse -Filter "libvpl.dll" -File -ErrorAction SilentlyContinue |
         Select-Object -First 1
  if ($hit) { $vplDll = $hit.FullName } else { $vplDll = $null }
}

# Package using the OBS 33 plugin layout:
#   release\<variant>\obs-qsvonevpl\obs-qsvonevpl.dll
#   release\<variant>\obs-qsvonevpl\libvpl.dll
#   release\<variant>\obs-qsvonevpl\data\locale\*.ini
# which maps directly onto the non-portable OBS 33 install location
#   C:\ProgramData\obs-studio\plugins\obs-qsvonevpl\
foreach ($t in $targets) {
  $dest = Join-Path $RepoRoot ("release\" + $t.Variant)
  if (Test-Path -LiteralPath $dest) { Remove-Item -LiteralPath $dest -Recurse -Force }
  $pluginDir = Join-Path $dest $TargetName
  $localeDir = Join-Path $pluginDir "data\locale"
  New-Item -ItemType Directory -Force -Path $localeDir | Out-Null
  Copy-Item -LiteralPath $t.Dll -Destination (Join-Path $pluginDir "$TargetName.dll") -Force
  Copy-Item -Path (Join-Path $localeSrc "*.ini") -Destination $localeDir -Force
  if (-not $vplDll) { throw "libvpl.dll not found under $buildDir; cannot package" }
  Copy-Item -LiteralPath $vplDll -Destination (Join-Path $pluginDir "libvpl.dll") -Force
  Write-Host ("[package] {0} -> {1}" -f $t.Variant, $pluginDir)
}

Write-Host ""
Write-Host "Done. Artifacts:"
foreach ($t in $targets) {
  Write-Host ("  release\{0}\obs-qsvonevpl\{1}.dll" -f $t.Variant, $TargetName)
}
