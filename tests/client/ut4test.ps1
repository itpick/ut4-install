<#
.SYNOPSIS
  ut4test.ps1 - automated client smoke/render test for a cooked UT4 Windows client.

.DESCRIPTION
  Same contract as ut4test.sh: for each map launch the client offline with bots (spectator),
  take timed screenshots + frame-time CSV via -csvExecCmds, quit, then run analyze.py
  (verdicts, summary.json, report.html). The client's outbound network is blocked with a
  Windows Firewall rule and the crash reporter is disabled.

.PARAMETER ClientDir  staged/installed client root (contains UnrealTournament.exe)
.PARAMETER Maps       maps.txt-style file or comma list "DM-Outpost23,CTF-Face:CTF"
.PARAMETER Rhi        warp        = D3D12 WARP software rasteriser (-warp)  [default; VMs without GPU]
                      d3d11warp   = -d3d11 -warp
                      native      = no RHI flags (real GPU)
.EXAMPLE
  powershell -File ut4test.ps1 -ClientDir F:\ut4ct\client -Maps maps.txt -Secs 45
#>
param(
  [Parameter(Mandatory=$true)][string]$ClientDir,
  [Parameter(Mandatory=$true)][string]$Maps,
  [string]$OutDir = (Join-Path $PWD "clienttest-out"),
  [string]$RunId = (Get-Date -Format "yyyyMMdd-HHmmss"),
  [int]$Secs = 60,
  [int]$WallSec = 600,
  [ValidateSet("warp","d3d11warp","native")][string]$Rhi = "warp",
  [string]$Baseline = "",
  [string]$Python = "python",
  [string]$Extra = "",
  [int]$Fps = 30,
  [bool]$Offscreen = $true,
  [string]$ShotCmd = "HighResShot 1280x720",
  [bool]$Lite = $true
)
$ErrorActionPreference = "Continue"
$Here = Split-Path -Parent $MyInvocation.MyCommand.Path
if (-not $Baseline) { $Baseline = Join-Path $Here "baseline.json" }
$exe = Join-Path $ClientDir "UnrealTournament.exe"
if (-not (Test-Path $exe)) { throw "not a client dir: $ClientDir" }
$ClientDir = (Resolve-Path $ClientDir).Path
New-Item -ItemType Directory -Force $OutDir | Out-Null
$OutDir = (Resolve-Path $OutDir).Path
$RunDir = Join-Path $OutDir $RunId
New-Item -ItemType Directory -Force $RunDir | Out-Null
$Saved = Join-Path $ClientDir "UnrealTournament\Saved"

# --- no network for the client, no crash reporting
$ruleName = "ut4test-block-" + ($ClientDir -replace '[^A-Za-z0-9]','_')
if (-not (Get-NetFirewallRule -DisplayName $ruleName -ErrorAction SilentlyContinue)) {
  New-NetFirewallRule -DisplayName $ruleName -Direction Outbound -Program $exe -Action Block | Out-Null
  New-NetFirewallRule -DisplayName ($ruleName + "-in") -Direction Inbound -Program $exe -Action Block | Out-Null
}
Get-ChildItem (Join-Path $ClientDir "Engine\Binaries\Win64") -Filter "CrashReportClient*.exe" -ErrorAction SilentlyContinue |
  ForEach-Object { Write-Host "note: crash reporter present at $($_.FullName); running with -nocrashreports" }

$frames = $Secs * $Fps
$s1 = [int]($frames / 3); $s2 = [int]($frames * 2 / 3); $s3 = $frames - 10

if (Test-Path $Maps) { $entries = Get-Content $Maps | Where-Object { $_ -and ($_ -notmatch '^\s*#') } }
else { $entries = $Maps -split ',' }

function Mode-For($m) {
  switch -Regex ($m) { '^DM-' {'DM'} '^TDM-' {'TDM'} '^CTF-' {'CTF'} '^FR-' {'FlagRun'} '^DUEL-' {'Duel'} default {'DM'} }
}
$liteCvars = @("r.DynamicGlobalIlluminationMethod=0","r.ReflectionMethod=2","r.Shadow.Virtual.Enable=0","r.AntiAliasingMethod=0",
  "r.AmbientOcclusionLevels=0","r.DepthOfFieldQuality=0","r.BloomQuality=0","r.MotionBlurQuality=0","r.SSR.Quality=0",
  "r.Streaming.PoolSize=400","r.Streaming.UseFixedPoolSize=1","r.Nanite=0","sg.ShadowQuality=0","sg.PostProcessQuality=0","r.VolumetricFog=0","g.TimeoutForBlockOnRenderFence=3600000") |
  ForEach-Object { "-ini:Engine:[SystemSettings]:$_" }
$warpArgs = "-warp -ini:Engine:[SystemSettings]:D3D12.ResidencyManagement=0 " + ($liteCvars -join " ")
$resX = 1280; $resY = 720
if ($Rhi -ne "native" -and $Lite) { $resX = 640; $resY = 360 }
$rhiArgs = switch ($Rhi) { "warp" { if ($Lite) { $warpArgs } else { "-warp -ini:Engine:[SystemSettings]:D3D12.ResidencyManagement=0" } } "d3d11warp" { "-d3d11 -warp" } default { "" } }
$benchPad = if ($Rhi -eq "native") { 12 } else { 2 }   # software rendering: every extra frame costs seconds
$offArg = if ($Offscreen) { "-RenderOffscreen" } else { "" }
Write-Host "[ut4test] run=$RunId client=$ClientDir secs=$Secs rhi=$Rhi"

foreach ($ent in $entries) {
  $p = $ent.Trim() -split ':'
  $map = $p[0]; $mode = if ($p.Count -gt 1 -and $p[1]) { $p[1] } else { Mode-For $map }
  $bots = if ($p.Count -gt 2) { $p[2] } else { 4 }
  $md = Join-Path $RunDir $map
  Remove-Item -Recurse -Force $md -ErrorAction SilentlyContinue
  New-Item -ItemType Directory -Force (Join-Path $md "saved") | Out-Null
  # clean Saved so each map's logs/shots are its own
  foreach ($d in "Logs","Screenshots","Profiling","Crashes") { Remove-Item -Recurse -Force (Join-Path $Saved $d) -ErrorAction SilentlyContinue }
  Write-Host "[ut4test] === $map mode=$mode bots=$bots"
  $expectBots = $true; $url = "$map`?Game=$mode`?BotFill=$bots`?SpectatorOnly=1"
  if ($mode -eq "none") { $expectBots = $false; $url = $map }
  $cmds = "r100:ViewNextPlayer,$($s1):$ShotCmd,$($s2-4):obj list class=UTBot,$($s2):$ShotCmd," +
          "$($s3-8):obj list class=UTCharacter,$($s3):$ShotCmd"
  # software renderers crawl once the last screenshot is queued; quit right after it (CSV is not written then, fps is meaningless on WARP anyway)
  if ($Rhi -ne "native") { $cmds += ",$($s3+8):quit" }
  $argStr = "`"$url`" -windowed -ResX=$resX -ResY=$resY -nosound -unattended -NOSPLASH -log -nocrashreports -NoCrashReportClient " +
            "-benchmark -fps=$Fps -benchmarkseconds=$($Secs+$benchPad) -csvCaptureFrames=$frames `"-csvExecCmds=$cmds`" -ExecCmds=`"stat unit`" $rhiArgs $offArg $Extra"
  $sw = [Diagnostics.Stopwatch]::StartNew()
  $proc = Start-Process -FilePath $exe -ArgumentList $argStr -PassThru -WorkingDirectory (Split-Path $exe) `
          -RedirectStandardOutput (Join-Path $md "stdout.log") -RedirectStandardError (Join-Path $md "stderr.log")
  $done = $proc.WaitForExit($WallSec * 1000)
  if (-not $done) { Write-Host "[ut4test] wall limit hit, killing"; Stop-Process -Id $proc.Id -Force; $rc = -999 } else { $proc.WaitForExit(); $rc = $proc.ExitCode }
  # leftover helper processes (crash reporter etc.)
  Get-Process CrashReportClient* -ErrorAction SilentlyContinue | Stop-Process -Force
  $sw.Stop()
  foreach ($d in "Logs","Screenshots","Profiling","Crashes") {
    $src = Join-Path $Saved $d
    if (Test-Path $src) { Copy-Item -Recurse -Force $src (Join-Path $md "saved\$d") }
  }
  $meta = @{ map=$map; mode=$mode; rc=$rc; wall=[int]$sw.Elapsed.TotalSeconds; expect_bots=$expectBots; platform="windows";
             shots_at=@($s1,$s2,$s3); cmdline=$argStr; rhi=$Rhi }
  ($meta | ConvertTo-Json -Compress) | Set-Content -Encoding ASCII (Join-Path $md "run.json")
  Write-Host "[ut4test] $map rc=$rc wall=$([int]$sw.Elapsed.TotalSeconds)s"
}
& $Python -I (Join-Path $Here "analyze.py") --run $RunDir --baseline $Baseline --platform windows --client $ClientDir
$arc = $LASTEXITCODE
Write-Host "[ut4test] report: $RunDir\report.html"
exit $arc
