#Requires -Version 5.1
<#
.SYNOPSIS
  Install obs-qsvonevpl for OBS 33, build a release zip and run a startup
  smoke test against the locally installed OBS 33.0.3.

.DESCRIPTION
  Steps:
    1. If OBS (obs64) is already running, write a "skipped" smoke-result.json
       and exit 0 (install and smoke test are skipped).
    2. Validate the release artifacts under release\uhd700\obs-qsvonevpl.
    3. Install into the OBS 33 non-portable plugin directory:
         C:\ProgramData\obs-studio\plugins\obs-qsvonevpl\obs-qsvonevpl.dll
         C:\ProgramData\obs-studio\plugins\obs-qsvonevpl\libvpl.dll
         C:\ProgramData\obs-studio\plugins\obs-qsvonevpl\data\locale\*.ini
       If ProgramData is not writable, fall back to
         <repo>\release\deploy\obs-qsvonevpl
       and start OBS with OBS_PLUGINS_PATH=<repo>\release\deploy.
    4. Package the plugin directory as release\obs-qsvonevpl-obs33.0.3-onevpl2.17.0.zip
       (zip root: obs-qsvonevpl/) and verify its 4 entries.
    5. Start OBS with --disable-updater --steam, wait for the plugin to show up
       in the new log (Loaded Modules + [QSV encoder: 'libvpl'] lines), then
       close OBS.
    6. Write release\smoke-result.json (pluginLoaded, encoderFound,
       logEvidence, installPath, notes) and exit 0.
#>
[CmdletBinding()]
param(
  [string]$RepoRoot = "",
  [string]$SourceDir = "",
  [string]$InstallRoot = "C:\ProgramData\obs-studio\plugins\obs-qsvonevpl",
  [string]$ObsExe = "C:\Program Files (x86)\Steam\steamapps\common\OBS Studio\bin\64bit\obs64.exe",
  [string]$ZipPath = "",
  [string]$ResultPath = "",
  [int]$WaitSec = 60,
  [int]$CloseSec = 20
)

$ErrorActionPreference = "Stop"

if (-not $RepoRoot) { $RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path }
if (-not $SourceDir) { $SourceDir = Join-Path $RepoRoot "release\uhd700\obs-qsvonevpl" }
if (-not $ZipPath) { $ZipPath = Join-Path $RepoRoot "release\obs-qsvonevpl-obs33.0.3-onevpl2.17.0.zip" }
if (-not $ResultPath) { $ResultPath = Join-Path $RepoRoot "release\smoke-result.json" }

$PluginDllName = "obs-qsvonevpl.dll"
$VplDllName = "libvpl.dll"

# Matches the "Loaded Modules:" entry (OBS prefixes log lines with a timestamp,
# e.g. "09:40:09.987:     obs-qsvonevpl.dll", but tolerate no timestamp too).
$ModuleLineRegex = '^(?:[0-9:.\-]+\s+)?\s*obs-qsvonevpl\.dll\s*$'
$QsvPrefixRegex = "\[QSV encoder: 'libvpl'\]"
$EncoderRegex = "\[QSV encoder: 'libvpl'\] QSV (AVC|AV1|HEVC|VP9) support"
$WarmupRegex = "\[QSV encoder: 'libvpl'\] VPL warm-up: .* OK"

function Write-SmokeResult {
  param(
    [bool]$PluginLoaded,
    [bool]$EncoderFound,
    [string]$LogEvidence,
    [string]$InstallPath,
    [string]$Notes
  )
  $dir = Split-Path -Parent $ResultPath
  if ($dir -and -not (Test-Path -LiteralPath $dir)) {
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
  }
  $obj = [ordered]@{
    pluginLoaded = $PluginLoaded
    encoderFound = $EncoderFound
    logEvidence  = $LogEvidence
    installPath  = $InstallPath
    notes        = $Notes
  }
  $json = $obj | ConvertTo-Json -Depth 4
  [System.IO.File]::WriteAllText($ResultPath, $json, (New-Object System.Text.UTF8Encoding($false)))
  Write-Host ("[result] {0}" -f $ResultPath)
  Write-Host $json
}

function Read-LogShared {
  param([string]$Path)
  if (-not (Test-Path -LiteralPath $Path)) { return "" }
  try {
    # OBS keeps the log open for writing while running; share ReadWrite/Delete.
    $share = [System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete
    $fs = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, $share)
    try {
      $sr = New-Object System.IO.StreamReader($fs, [System.Text.Encoding]::UTF8)
      try { return $sr.ReadToEnd() } finally { $sr.Dispose() }
    } finally {
      if ($fs) { $fs.Dispose() }
    }
  } catch {
    return ""
  }
}

function Send-EnterToProcess {
  param([int]$ProcessId)
  try {
    $wshell = New-Object -ComObject WScript.Shell
    $activated = $wshell.AppActivate($ProcessId)
    # Only send keys when the OBS window was actually activated, so Enter is
    # never typed into some other foreground window.
    if (-not $activated) { return $false }
    Start-Sleep -Milliseconds 500
    $wshell.SendKeys('{ENTER}')
    return $true
  } catch {
    return $false
  }
}

# ---------------------------------------------------------------------------
# 1. Refuse to run while OBS is open
# ---------------------------------------------------------------------------
$runningObs = @(Get-Process -Name "obs64" -ErrorAction SilentlyContinue)
if ($runningObs.Count -gt 0) {
  Write-Host "[skip] OBS (obs64) is running (PID $($runningObs[0].Id)); skipping install and smoke test."
  Write-SmokeResult -PluginLoaded $false -EncoderFound $false -LogEvidence "" `
    -InstallPath $InstallRoot -Notes "OBS 正在运行，跳过安装与冒烟测试"
  exit 0
}

# ---------------------------------------------------------------------------
# 2. Validate release artifacts and OBS executable
# ---------------------------------------------------------------------------
$srcDll = Join-Path $SourceDir $PluginDllName
$srcVpl = Join-Path $SourceDir $VplDllName
$srcLocaleDir = Join-Path $SourceDir "data\locale"
$requiredFiles = @(
  $srcDll,
  $srcVpl,
  (Join-Path $srcLocaleDir "en-US.ini"),
  (Join-Path $srcLocaleDir "zh-CN.ini")
)
foreach ($f in $requiredFiles) {
  if (-not (Test-Path -LiteralPath $f)) {
    throw "Missing release artifact: $f (run scripts\Build-Local.ps1 first)"
  }
}
if (-not (Test-Path -LiteralPath $ObsExe)) {
  throw "OBS executable not found: $ObsExe"
}

$notes = New-Object System.Collections.Generic.List[string]

# ---------------------------------------------------------------------------
# 3. Install into the OBS 33 plugin layout
# ---------------------------------------------------------------------------
function Copy-PluginPayload {
  param([string]$DestinationRoot)
  $localeDest = Join-Path $DestinationRoot "data\locale"
  New-Item -ItemType Directory -Force -Path $localeDest | Out-Null
  Copy-Item -LiteralPath $srcDll -Destination (Join-Path $DestinationRoot $PluginDllName) -Force
  Copy-Item -LiteralPath $srcVpl -Destination (Join-Path $DestinationRoot $VplDllName) -Force
  Copy-Item -Path (Join-Path $srcLocaleDir "*.ini") -Destination $localeDest -Force
}

$actualInstallRoot = $InstallRoot
$usedEnvPathFallback = $false
try {
  Copy-PluginPayload -DestinationRoot $InstallRoot
  Write-Host ("[install] copied plugin to {0}" -f $InstallRoot)
} catch {
  $ex = $_.Exception
  $isAccessDenied = ($ex -is [System.UnauthorizedAccessException]) -or
                    ($ex.InnerException -is [System.UnauthorizedAccessException]) -or
                    ($ex.Message -match 'Access|Unauthorized|拒绝访问')
  if (-not $isAccessDenied) { throw }
  Write-Warning ("Cannot write to {0} ({1}); falling back to OBS_PLUGINS_PATH deployment" -f $InstallRoot, $ex.Message)
  $deployRoot = Join-Path $RepoRoot "release\deploy"
  $actualInstallRoot = Join-Path $deployRoot "obs-qsvonevpl"
  Copy-PluginPayload -DestinationRoot $actualInstallRoot
  $env:OBS_PLUGINS_PATH = $deployRoot
  $usedEnvPathFallback = $true
  Write-Host ("[install] copied plugin to {0} (OBS_PLUGINS_PATH={1})" -f $actualInstallRoot, $deployRoot)
  $notes.Add("无法写入 C:\ProgramData，已回退安装到 $actualInstallRoot 并设置 OBS_PLUGINS_PATH=$deployRoot")
}

# ---------------------------------------------------------------------------
# 4. Package release zip: obs-qsvonevpl/{obs-qsvonevpl.dll, libvpl.dll, data/locale/*.ini}
# ---------------------------------------------------------------------------
$stageRoot = Join-Path $RepoRoot "release\stage"
$stagePlugin = Join-Path $stageRoot "obs-qsvonevpl"
if (Test-Path -LiteralPath $stageRoot) { Remove-Item -LiteralPath $stageRoot -Recurse -Force }
New-Item -ItemType Directory -Force -Path (Join-Path $stagePlugin "data\locale") | Out-Null
Copy-Item -LiteralPath $srcDll -Destination (Join-Path $stagePlugin $PluginDllName) -Force
Copy-Item -LiteralPath $srcVpl -Destination (Join-Path $stagePlugin $VplDllName) -Force
Copy-Item -Path (Join-Path $srcLocaleDir "*.ini") -Destination (Join-Path $stagePlugin "data\locale") -Force

$zipDir = Split-Path -Parent $ZipPath
if ($zipDir -and -not (Test-Path -LiteralPath $zipDir)) {
  New-Item -ItemType Directory -Force -Path $zipDir | Out-Null
}
if (Test-Path -LiteralPath $ZipPath) { Remove-Item -LiteralPath $ZipPath -Force }
Compress-Archive -Path $stagePlugin -DestinationPath $ZipPath -CompressionLevel Optimal -Force

try { Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction SilentlyContinue } catch { }
$expectedEntries = @(
  "obs-qsvonevpl/obs-qsvonevpl.dll",
  "obs-qsvonevpl/libvpl.dll",
  "obs-qsvonevpl/data/locale/en-US.ini",
  "obs-qsvonevpl/data/locale/zh-CN.ini"
)
$zipHandle = [System.IO.Compression.ZipFile]::OpenRead($ZipPath)
try {
  $entryNames = @($zipHandle.Entries | ForEach-Object { $_.FullName -replace '\\', '/' })
} finally {
  $zipHandle.Dispose()
}
$missingEntries = @($expectedEntries | Where-Object { $entryNames -notcontains $_ })
if ($missingEntries.Count -gt 0) {
  throw ("Zip verification failed for '{0}': missing entries [{1}]; found [{2}]" -f `
    $ZipPath, ($missingEntries -join ", "), ($entryNames -join ", "))
}
Write-Host ("[package] {0} (entries: {1})" -f $ZipPath, ($entryNames -join ", "))
$notes.Add("安装包：$ZipPath")

# ---------------------------------------------------------------------------
# 5. Launch OBS 33 and watch the new log
# ---------------------------------------------------------------------------
$logDir = Join-Path $env:APPDATA "obs-studio\logs"
if (-not (Test-Path -LiteralPath $logDir)) {
  New-Item -ItemType Directory -Force -Path $logDir | Out-Null
}
$logsBefore = @{}
Get-ChildItem -LiteralPath $logDir -Filter "*.txt" -File -ErrorAction SilentlyContinue |
  ForEach-Object { $logsBefore[$_.Name] = $true }

Write-Host ("[smoke] starting OBS: {0} --disable-updater --steam" -f $ObsExe)
$obsArgs = @('--disable-updater', '--steam')
$p = Start-Process -FilePath $ObsExe -ArgumentList $obsArgs -WorkingDirectory (Split-Path -Parent $ObsExe) -PassThru

$logPath = $null
$logText = ""
$deadline = (Get-Date).AddSeconds($WaitSec)
$pluginLoaded = $false
$encoderFound = $false
$warmupSeen = $false
$pluginSeenAt = $null
$graceSec = 15
$exitedEarly = $false
$safeModeEnabled = $false
$localeFail = $false
$promptAttempts = 0
$lastPromptAttempt = [datetime]::MinValue
$promptNoteAdded = $false
$lastExitCode = $null

while ((Get-Date) -lt $deadline) {
  if (-not $logPath) {
    $newLog = Get-ChildItem -LiteralPath $logDir -Filter "*.txt" -File -ErrorAction SilentlyContinue |
              Where-Object { -not $logsBefore.ContainsKey($_.Name) } |
              Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if ($newLog) {
      $logPath = $newLog.FullName
      Write-Host ("[smoke] new log file: {0}" -f $logPath)
    }
  }

  if ($logPath) {
    $fresh = Read-LogShared -Path $logPath
    if ($fresh -or -not $logText) { $logText = $fresh }

    # Unclean-shutdown dialog: default button is "Launch Normal" (third-party
    # plugins enabled), so pressing Enter accepts it.
    if ($logText -match 'Crash or unclean shutdown detected' -and
        $logText -notmatch '\[Safe Mode\] .*launch selected' -and
        $promptAttempts -lt 8 -and
        ((Get-Date) - $lastPromptAttempt).TotalSeconds -ge 2) {
      $promptAttempts++
      $lastPromptAttempt = Get-Date
      $activated = Send-EnterToProcess -ProcessId $p.Id
      if (-not $promptNoteAdded) {
        $promptNoteAdded = $true
        if ($activated) {
          $notes.Add("检测到非正常退出提示框，已发送 Enter 选择 Launch Normal")
        } else {
          $notes.Add("检测到非正常退出提示框，但 AppActivate 失败，未能发送 Enter")
        }
      }
    }

    $pluginLoaded = ($logText -match "(?m)$ModuleLineRegex") -or ($logText -match $QsvPrefixRegex)
    $encoderFound = ($logText -match $EncoderRegex) -or ($logText -match $WarmupRegex)
    $warmupSeen = ($logText -match $WarmupRegex)
    $safeModeEnabled = ($logText -match 'Safe Mode enabled\.')
    $localeFail = ($logText -match "Failed to load 'en-US' text for module: 'obs-qsvonevpl'")

    if ($pluginLoaded) {
      if (-not $pluginSeenAt) { $pluginSeenAt = Get-Date }
      $sincePlugin = ((Get-Date) - $pluginSeenAt).TotalSeconds
      $loadedSectionSeen = ($logText -match 'Loaded Modules:')
      # Done once the module is loaded, the VPL warm-up finished (or the
      # grace period elapsed) and the "Loaded Modules:" list has been logged
      # (it is written after all modules finished loading).
      if (($warmupSeen -and $loadedSectionSeen) -or ($sincePlugin -ge $graceSec) -or
          ($warmupSeen -and $sincePlugin -ge 8)) { break }
    }
    if ($safeModeEnabled -and ($logText -match 'Loaded Modules:')) { break }
  }

  $p.Refresh()
  if ($p.HasExited) {
    $exitedEarly = $true
    try { $lastExitCode = $p.ExitCode } catch { $lastExitCode = $null }
    break
  }
  Start-Sleep -Seconds 1
}

# ---------------------------------------------------------------------------
# 6. Close OBS (graceful first, Enter for modal dialogs, force as last resort)
# ---------------------------------------------------------------------------
if (-not $p.HasExited) {
  try { [void]$p.CloseMainWindow() } catch { }
  $closeDeadline = (Get-Date).AddSeconds($CloseSec)
  while ((Get-Date) -lt $closeDeadline) {
    $p.Refresh()
    if ($p.HasExited) { break }
    Start-Sleep -Milliseconds 500
  }
  if (-not $p.HasExited) {
    Write-Host "[close] OBS still running; sending Enter to dismiss any modal dialog ..."
    [void](Send-EnterToProcess -ProcessId $p.Id)
    Start-Sleep -Seconds 3
    $p.Refresh()
  }
  if (-not $p.HasExited) {
    try { [void]$p.CloseMainWindow() } catch { }
    $retryDeadline = (Get-Date).AddSeconds(3)
    while ((Get-Date) -lt $retryDeadline) {
      $p.Refresh()
      if ($p.HasExited) { break }
      Start-Sleep -Milliseconds 500
    }
  }
  if (-not $p.HasExited) {
    Write-Host ("[close] OBS did not exit; forcing termination of PID {0}" -f $p.Id)
    try { Stop-Process -Id $p.Id -Force -ErrorAction Stop } catch { }
    Start-Sleep -Seconds 2
    $p.Refresh()
    $notes.Add("OBS 未在限定时间内正常退出，已强制结束，下次启动可能出现非正常退出对话框")
  }
}

# Re-read the log after shutdown so the final lines are captured
if ($logPath) {
  Start-Sleep -Milliseconds 1000
  $finalText = Read-LogShared -Path $logPath
  if ($finalText) { $logText = $finalText }
  $pluginLoaded = ($logText -match "(?m)$ModuleLineRegex") -or ($logText -match $QsvPrefixRegex)
  $encoderFound = ($logText -match $EncoderRegex) -or ($logText -match $WarmupRegex)
  $warmupSeen = ($logText -match $WarmupRegex)
  $safeModeEnabled = ($logText -match 'Safe Mode enabled\.')
  $localeFail = ($logText -match "Failed to load 'en-US' text for module: 'obs-qsvonevpl'")
}

# ---------------------------------------------------------------------------
# 7. Diagnostics + smoke-result.json
# ---------------------------------------------------------------------------
$cmdLineOk = ($logText -match 'Command Line Arguments:.*--disable-updater')
$portableFalse = ($logText -match 'Portable mode: false')
$cleanShutdown = ($logText -match 'Number of memory leaks:')

if (-not $logPath) {
  $notes.Add("在 $WaitSec 秒内未发现新的 OBS 日志文件（$logDir）")
}
if ($exitedEarly) {
  $notes.Add("OBS 进程在等待期间提前退出（exit code: $lastExitCode）")
}
if ($safeModeEnabled) {
  $notes.Add("日志显示 Safe Mode enabled.，安全模式下不会加载第三方插件")
}
if ($localeFail) {
  $notes.Add("日志显示 Failed to load 'en-US' text for module: 'obs-qsvonevpl'，请检查 data 目录布局")
}
if ($logPath -and -not $cmdLineOk) {
  $notes.Add("日志中未出现 'Command Line Arguments: --disable-updater'，日志可能不是本次启动产生的")
}
if ($logPath -and -not $portableFalse) {
  $notes.Add("日志中未出现 'Portable mode: false'")
}
if ($logPath -and $pluginLoaded -and -not $encoderFound) {
  $notes.Add("插件已加载，但日志中未发现 QSV/oneVPL 编码器注册信息")
}
if ($cleanShutdown) {
  $notes.Add("OBS 正常退出（日志含 Number of memory leaks:）")
} elseif ($logPath -and -not $exitedEarly) {
  $notes.Add("OBS 退出后日志未出现 'Number of memory leaks:'")
}
if (-not $pluginLoaded) {
  if (-not $exitedEarly -and $logPath) {
    $notes.Add("等待 ${WaitSec}s 超时，未在日志中确认插件加载")
  }
  if ($logText) {
    $tail = $logText
    if ($tail.Length -gt 1500) { $tail = $tail.Substring($tail.Length - 1500) }
    $notes.Add("日志尾部：`n$tail")
  }
}

# Evidence: new log path + Loaded Modules line(s) + all [QSV encoder: 'libvpl'] lines
$evidenceLines = New-Object System.Collections.Generic.List[string]
if ($logPath) { $evidenceLines.Add($logPath) }
if ($logText) {
  $allLines = $logText -split "\r?\n"
  $moduleLines = @($allLines | Where-Object { $_ -match $ModuleLineRegex } | Select-Object -First 2)
  if ($moduleLines.Count -gt 0) {
    $evidenceLines.Add("Loaded Modules:")
    foreach ($l in $moduleLines) { $evidenceLines.Add($l) }
  }
  $qsvLines = @($allLines | Where-Object { $_ -match $QsvPrefixRegex } | Select-Object -First 30)
  foreach ($l in $qsvLines) { $evidenceLines.Add($l) }
}
$evidence = ($evidenceLines -join "`n")
if ($evidence.Length -gt 1500) { $evidence = $evidence.Substring(0, 1500) }

$notes.Insert(0, "安装路径：$actualInstallRoot")
$notesText = ($notes -join "；")
Write-Host ("[smoke] pluginLoaded={0} encoderFound={1} installPath={2}" -f $pluginLoaded, $encoderFound, $actualInstallRoot)
Write-SmokeResult -PluginLoaded $pluginLoaded -EncoderFound $encoderFound -LogEvidence $evidence `
  -InstallPath $actualInstallRoot -Notes $notesText
exit 0
