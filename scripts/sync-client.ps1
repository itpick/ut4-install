param([string]$Platform, [string]$BuildTag, [string]$InstallDir)
#
# sync-client.ps1 - PowerShell port of scripts/sync-client.sh (Windows installer).
# Incrementally sync a UT4 client from the content-addressed store to $InstallDir:
# download ONLY files whose sha256 differs from the installed manifest, pull their
# blocks from release client-<platform>-store, assemble + SHA-256 verify each file.
# Parses the tab-separated manifest.tsv (no ConvertFrom-Json). Runs in-process
# (invoked by install.ps1 via ScriptBlock) or standalone.
$ErrorActionPreference = "Stop"
$Repo     = if ($env:UT_REPO) { $env:UT_REPO } else { "ut4-hub/ut4-install" }
$StoreTag = "client-$Platform-store"
# UE 5.9 line: client-<plat>-59-<channel> builds live in their own block store (docs/RELEASE-5.9.md)
if ($BuildTag -like "client-$Platform-59-*") { $StoreTag = "client-$Platform-store-59" }
$DlBase   = if ($env:UT_RELEASE_BASE) { $env:UT_RELEASE_BASE } else { "https://github.com/$Repo/releases/download" }   # UT_RELEASE_BASE: test hook
$Par      = if ($env:UT_PAR) { [int]$env:UT_PAR } else { 6 }
# Optional self-hosted mirror (CDN/origin) tried first for the manifest + every block, with
# GitHub as the backup/source of truth (ut4-install#23). Off by default: empty = zero behavior
# change. Layout must mirror GitHub Releases exactly: $MirrorBase/<tag>/<asset>.
$MirrorBase = if ($env:UT_MIRROR_BASE) { $env:UT_MIRROR_BASE } else { "" }
$Cache    = Join-Path $InstallDir ".blockcache"
$Local    = Join-Path $InstallDir ".installed-manifest.tsv"

# ---- progress UI: one Write-Progress band (phase title + bar) by default; the verbose
# per-step log is hidden unless -Details/UT_DETAILS or the live 'd' key toggles it on.
# Shares state with install.ps1 through $global:UTDetailed so the toggle is sticky. ----
if ($null -eq $global:UTDetailed) { $global:UTDetailed = ($env:UT_DETAILS -eq '1') }
$script:Phase = "Checking for updates"
function Poll-Toggle {
  try {
    while ([Console]::KeyAvailable) {
      $k = [Console]::ReadKey($true)
      if ("$($k.KeyChar)" -match '[dD]') {
        $global:UTDetailed = -not $global:UTDetailed
        if ($global:UTDetailed) { try { Write-Progress -Activity $script:Phase -Completed } catch {}; Write-Host "  -- details ON (press d to hide) --" -ForegroundColor DarkGray }
        else { Write-Host "  -- details OFF --" -ForegroundColor DarkGray }
      }
    }
  } catch {}
}
function Phase($t) {
  $script:Phase = $t
  if ($global:UTDetailed) { Write-Host ""; Write-Host ("==> {0}" -f $t) -ForegroundColor Cyan }
  else { Write-Progress -Activity $t -Status "working ... (press d for details)" -PercentComplete 0 }
}
function Prog([int]$p, [string]$s) {
  Poll-Toggle
  if ($p -lt 0) { $p = 0 } elseif ($p -gt 100) { $p = 100 }
  if (-not $global:UTDetailed) { Write-Progress -Activity $script:Phase -Status $s -PercentComplete $p }
}
function Detail($m) { if ($global:UTDetailed) { Write-Host ("[{0}] {1}" -f (Get-Date -Format HH:mm:ss), $m) -ForegroundColor DarkGray } }

# A cached block is valid iff it hashes to its own name (blocks are content-addressed). Split
# parts are named <filesha>.part-xx (not name-verifiable) -> accept if non-empty; the assembled
# file's sha256 (step 5) is the backstop. Catches truncated/corrupt but non-empty downloads.
function Block-Valid($path, $name) {
  if (-not (Test-Path $path) -or (Get-Item $path).Length -eq 0) { return $false }
  if ($name -like '*.part-*') { return $true }
  return ((Get-FileHash -Algorithm SHA256 -Path $path).Hash.ToLower() -eq $name.ToLower())
}

New-Item -ItemType Directory -Force -Path $InstallDir | Out-Null
New-Item -ItemType Directory -Force -Path $Cache | Out-Null

# 1) fetch manifest.tsv. NB: download to a file, not .Content - GitHub serves release
# assets as octet-stream so .Content is a byte[]. tab-separated: path sha256 size blocks-csv
Phase "Checking for updates"
Detail "fetching manifest for $BuildTag ..."
$mfile = Join-Path $Cache "manifest.tsv"
$gotManifest = $false
if ($MirrorBase) {
  try { Invoke-WebRequest -Uri "$MirrorBase/$BuildTag/manifest.tsv" -OutFile $mfile -UseBasicParsing -TimeoutSec 5; $gotManifest = $true } catch {}
}
if (-not $gotManifest) {
  try { Invoke-WebRequest -Uri "$DlBase/$BuildTag/manifest.tsv" -OutFile $mfile -UseBasicParsing }
  catch { throw "no manifest.tsv at $BuildTag" }
}
# 1b) verify the signed release index and pin the manifest to it (docs/SIGNING.md). Signed-but-wrong
# is fatal in both modes; an unsigned release only warns unless UT_REQUIRE_SIGNATURE=1. Errors are
# tagged UT_SIGFAIL so install.ps1 does not "fall back" to another download path for them.
if (-not (Get-Command UT-Verify-Index -ErrorAction SilentlyContinue)) {
  $rawBase = if ($env:UT_RAW_BASE) { $env:UT_RAW_BASE } else { "https://raw.githubusercontent.com/$Repo/main" }
  try {
    $libtext = (Invoke-WebRequest -Uri "$rawBase/scripts/ut-verify.ps1" -UseBasicParsing).Content
    if ($libtext -is [byte[]]) { $libtext = [Text.Encoding]::UTF8.GetString($libtext) }
    . ([ScriptBlock]::Create($libtext))
  } catch {}
}
$signed = $false
if (Get-Command UT-Verify-Index -ErrorAction SilentlyContinue) {
  $env:UT_REPO = $Repo; if ($MirrorBase) { $env:UT_MIRROR_BASE = $MirrorBase }
  $src = UT-Verify-Index $BuildTag (Join-Path $InstallDir ".ut-seq")
  if ($src -eq 1) { throw "UT_SIGFAIL: signed release index for $BuildTag did not verify" }
  if ($src -eq 0) {
    $signed = $true; Write-Host "OK  release index signature verified (sequence $($global:UT_IdxSeq))" -ForegroundColor Green
    if (-not (UT-Check-File $mfile "manifest.tsv")) {
      # a mirror may be stale: retry the manifest straight from GitHub before giving up
      try { Invoke-WebRequest -Uri "$DlBase/$BuildTag/manifest.tsv" -OutFile $mfile -UseBasicParsing } catch {}
      if (-not (UT-Check-File $mfile "manifest.tsv")) { throw "UT_SIGFAIL: manifest.tsv does not match the signed index" }
    }
  }
} elseif ($env:UT_REQUIRE_SIGNATURE -eq '1') {
  throw "UT_SIGFAIL: signature verification unavailable (could not load ut-verify.ps1) and UT_REQUIRE_SIGNATURE=1"
} else {
  Write-Host "!   signature library unavailable - continuing WITHOUT signature verification" -ForegroundColor Yellow
}
$files = @()
foreach ($ln in (Get-Content $mfile)) {
  if ($ln -eq "") { continue }
  $p = $ln -split "`t"
  $files += [pscustomobject]@{ path=$p[0]; sha256=$p[1]; size=$p[2]; blocks=@($p[3] -split ',') }
}
$nf = $files.Count
Detail "manifest lists $nf files"
Prog 5 "$nf files in manifest"

# 2) installed shas
$lsha = @{}
if (Test-Path $Local) { foreach ($ln in (Get-Content $Local)) { if ($ln -ne "") { $q = $ln -split "`t"; $lsha[$q[0]] = $q[1] } } }

# 3) which files changed?
$need = @()
$idx = 0
foreach ($f in $files) {
  $idx++
  if (($idx % 25) -eq 0) { Prog (5 + [int](10 * $idx / [Math]::Max($nf,1))) "checking $idx / $nf files" }
  $target = Join-Path $InstallDir ($f.path -replace '/','\')
  # Bootstrap: no recorded manifest entry but the file is already on disk (bulk-tarball
  # install or interrupted sync) -> hash it so unchanged files are skipped, not re-downloaded.
  $osha = $lsha[$f.path]
  if (-not $osha -and (Test-Path $target)) { $osha = (Get-FileHash -Algorithm SHA256 -Path $target).Hash.ToLower() }
  if ($osha -eq $f.sha256 -and (Test-Path $target)) { continue }
  $need += $f
}
Detail ("need to update {0}/{1} files" -f $need.Count, $nf)

if ($need.Count -eq 0) {
  Prog 100 "already up to date"
} else {
  # 4) unique blocks to fetch
  $blockset = @{}
  foreach ($f in $need) { foreach ($b in $f.blocks) { if ($b -ne "" -and $b -ne "-") { $blockset[$b] = 1 } } }
  $blist = @($blockset.Keys)
  Phase "Downloading UT4"
  Detail ("fetching {0} unique blocks (parallel x{1}) ..." -f $blist.Count, $Par)

  # download with integrity verification: each single-sha block must hash to its name; corrupt or
  # truncated blocks are dropped and re-fetched (a non-empty but short block would otherwise
  # assemble into a bad file). No -C - resume: rm a bad partial and pull it fresh.
# -- download stall protection (docs/RELEASE-5.9.md) --------------------------------------------------------------
  # GitHub sometimes serves a connection at ~25 KB/s for hours while a fresh one runs at 30 MB/s. Curl-Spawn starts curl.exe so
  # that a transfer slower than UT_MIN_SPEED bytes/s (default 65536; 0 = off) for UT_STALL_TIME s (default 45) is aborted and
  # retried on a new connection (resuming with -C -); if that still fails ONE final plain attempt (no speed limit) runs, so
  # slow links still finish. A stall abort drops a marker file; callers halve their parallelism when they see it.
  function Curl-Spawn([string]$curl, [string]$curlArgs, [string]$marker) {
    $min   = if ($env:UT_MIN_SPEED) { [int64]$env:UT_MIN_SPEED } else { 65536 }
    $stall = if ($env:UT_STALL_TIME) { [int]$env:UT_STALL_TIME } else { 45 }
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
    if ($min -le 0) { $psi.FileName = $curl; $psi.Arguments = "$curlArgs --retry 3 --retry-delay 2" }
    else {
      $prot  = "`"$curl`" $curlArgs --retry 6 --retry-delay 2 --speed-limit $min --speed-time $stall"
      $plain = "`"$curl`" $curlArgs --retry 3 --retry-delay 2"
      $psi.FileName = "cmd.exe"; $psi.Arguments = "/d /s /c `"$prot || (echo stall>`"$marker`" & $plain)`""
    }
    return [System.Diagnostics.Process]::Start($psi)
  }
  function Stall-Seen([string]$marker) { if (Test-Path -LiteralPath $marker) { Remove-Item -LiteralPath $marker -Force -ErrorAction SilentlyContinue; return $true }; return $false }
  $StallMarker = Join-Path $InstallDir ".ut-stall"; Remove-Item -LiteralPath $StallMarker -Force -ErrorAction SilentlyContinue
  function Fetch-Blocks($blocks, $base, $grandTotal, $already) {
    $curl = (Get-Command curl.exe -ErrorAction SilentlyContinue).Source
    $queue = New-Object System.Collections.Queue
    foreach ($b in $blocks) { $queue.Enqueue($b) }
    $active = @()
    while ($queue.Count -gt 0 -or $active.Count -gt 0) {
      while ($active.Count -lt $Par -and $queue.Count -gt 0) {
        $b = $queue.Dequeue(); $out = Join-Path $Cache $b; $url = "$base/$StoreTag/$b"
        Remove-Item $out -Force -ErrorAction SilentlyContinue
        if ($curl) {
          $active += Curl-Spawn $curl "-fL -o `"$out`" `"$url`"" $StallMarker
        } else {
          Invoke-WebRequest -Uri $url -OutFile $out -UseBasicParsing
        }
      }
      if ($active.Count -gt 0) { Start-Sleep -Milliseconds 200; $active = @($active | Where-Object { -not $_.HasExited }) }
      if (Stall-Seen $StallMarker) { if ($script:Par -gt 1) { $script:Par = [int][Math]::Ceiling($script:Par / 2) }; Detail "slow/stalled connection - downloading $($script:Par) at a time" }
      $done = $already + ($grandTotal - $already - $queue.Count - $active.Count)
      Prog ([int](100 * $done / [Math]::Max($grandTotal,1))) ("$done / $grandTotal files")
    }
  }
  # First pass: the mirror if configured (self-host - ut4-install#23), else GitHub directly.
  $firstBase = if ($MirrorBase) { $MirrorBase } else { $DlBase }
  if ($MirrorBase) { Detail "trying self-hosted mirror first ($MirrorBase) ..." }
  $missing = @($blist | Where-Object { -not (Block-Valid (Join-Path $Cache $_) $_) })
  $have = $blist.Count - $missing.Count
  Fetch-Blocks $missing $firstBase $blist.Count $have
  # Second pass: re-fetch anything incomplete/corrupt/missing - always from GitHub. This is both
  # the existing corrupt-download retry AND the mirror-miss fallback: a mirror missing some
  # blocks (lazy-seeded CDN, partial rsync, unreachable) degrades to plain GitHub for just the
  # blocks it didn't have, instead of failing the whole sync.
  # only re-check what was just downloaded: everything else was validated in $missing above
  $bad = @($missing | Where-Object { -not (Block-Valid (Join-Path $Cache $_) $_) })
  if ($bad.Count -gt 0) {
    if ($firstBase -ne $DlBase) { Detail "some blocks missing on the mirror - falling back to GitHub ..." }
    else { Detail "re-fetching incomplete/corrupt blocks ..." }
    Fetch-Blocks $bad $DlBase $blist.Count ($blist.Count - $bad.Count)
    foreach ($b in $bad) { if (-not (Block-Valid (Join-Path $Cache $b) $b)) { throw "block bad/missing: $b (re-run to resume)" } }
  }

  # 5) assemble each file from its blocks (in order) and verify sha256
  Phase "Verifying files"
  $ai = 0; $an = $need.Count
  foreach ($f in $need) {
    $ai++
    Prog ([int](100 * $ai / [Math]::Max($an,1))) ("$ai / $an files")
    $target = Join-Path $InstallDir ($f.path -replace '/','\')
    New-Item -ItemType Directory -Force -Path (Split-Path $target -Parent) | Out-Null
    $tmp = "$target.uttmp"
    $o = [System.IO.File]::Create($tmp)
    try { foreach ($b in $f.blocks) { if ($b -eq "" -or $b -eq "-") { continue }; $in = [System.IO.File]::OpenRead((Join-Path $Cache $b)); try { $in.CopyTo($o) } finally { $in.Close() } } }
    finally { $o.Close() }
    $got = (Get-FileHash -Algorithm SHA256 -Path $tmp).Hash.ToLower()
    if ($got -ne $f.sha256.ToLower()) {
      Remove-Item $tmp -Force -ErrorAction SilentlyContinue
      # .part-* blocks can't be checked by name, so a bad one would be reused on every run:
      # drop this file's blocks so the next run re-fetches them.
      foreach ($b in $f.blocks) { if ($b -ne "" -and $b -ne "-") { Remove-Item (Join-Path $Cache $b) -Force -ErrorAction SilentlyContinue } }
      throw ("sha mismatch: {0}" -f $f.path)
    }
    Move-Item -Force $tmp $target
  }
  Detail ("assembled + verified {0} files" -f $need.Count)
}

# 6) clean update: remove files in the old manifest but not the new one
if (Test-Path $Local) {
  $newpaths = @{}; foreach ($f in $files) { $newpaths[$f.path] = 1 }
  foreach ($ln in (Get-Content $Local)) {
    if ($ln -ne "") { $q = $ln -split "`t"; if (-not $newpaths[$q[0]]) { $t = Join-Path $InstallDir ($q[0] -replace '/','\'); Remove-Item $t -Force -ErrorAction SilentlyContinue; Detail "removed $($q[0])" } }
  }
}

# 7) record installed manifest (copy out of cache before deleting it), drop the block cache
Copy-Item -Force $mfile $Local
Remove-Item -Recurse -Force $Cache -ErrorAction SilentlyContinue
try { Write-Progress -Activity $script:Phase -Completed } catch {}
Detail ("SYNC-OK {0} -> {1} ({2} files updated)" -f $BuildTag, $InstallDir, $need.Count)
