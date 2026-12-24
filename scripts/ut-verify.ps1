# ut-verify.ps1 - signed release-index verification for the Windows installer (PowerShell 5.1 + 7).
# Dot-sourced by install.ps1 and sync-client.ps1; see docs/SIGNING.md. Same rules as ut-verify.sh:
#   * trust anchor = the allowed_signers file the installer wrote ($env:UT_ALLOWED_SIGNERS)
#   * soft mode (default): an UNSIGNED release only warns; strict ($env:UT_REQUIRE_SIGNATURE=1) refuses
#   * a PRESENT-but-bad signature (invalid / expired / rolled back / wrong tag) is always fatal
# UT-Verify-Index <tag> <stateDir> returns 0 verified, 2 unsigned (tolerated), 1 failure.
# On 0: $global:UT_IdxFiles (name -> @{sha256;size}) and $global:UT_IdxSeq are set.

$global:UT_IdxFiles = @{}
$global:UT_IdxSeq   = 0

function UT-Strict { return ($env:UT_REQUIRE_SIGNATURE -eq '1') }
function UT-Unsigned([string]$why) {
  if (UT-Strict) { Write-Host "X   $why - refusing to continue (UT_REQUIRE_SIGNATURE=1)" -ForegroundColor Red; return 1 }
  Write-Host "!   $why - continuing WITHOUT signature verification" -ForegroundColor Yellow
  return 2
}
function UT-SigErr([string]$m) { Write-Host "X   $m" -ForegroundColor Red }

function UT-Find-SshKeygen {
  # prefer the OpenSSH Client that ships with Windows 10 (1809+) / 11, then anything on PATH
  $p = Join-Path $env:SystemRoot 'System32\OpenSSH\ssh-keygen.exe'
  if (Test-Path $p) { return $p }
  $c = Get-Command ssh-keygen.exe -ErrorAction SilentlyContinue
  if ($c) { return $c.Source }
  return $null
}

# Run a native exe with stdin from a file (or NUL) and stdout+stderr captured to a file, through
# cmd.exe redirection. Piped stdio made Windows' ssh-keygen -Y verify hang on a bad signature,
# and a hard timeout guards against any other hang. Returns @{ code; out }.
function UT-Run([string]$exe, [string]$argline, [string]$stdinFile) {
  $tmp = Join-Path ([IO.Path]::GetTempPath()) ("utrun." + [guid]::NewGuid().ToString('N') + ".txt")
  $in = if ($stdinFile) { "`"$stdinFile`"" } else { 'NUL' }
  $cmd = "/c `"`"$exe`" $argline < $in > `"$tmp`" 2>&1`""
  $p = Start-Process -FilePath cmd.exe -ArgumentList $cmd -WindowStyle Hidden -PassThru
  $code = 124
  if ($p.WaitForExit(60000)) { $code = $p.ExitCode } else { try { & taskkill.exe /T /F /PID $p.Id 2>&1 | Out-Null } catch {} }
  $out = ''; if (Test-Path $tmp) { $out = [IO.File]::ReadAllText($tmp); Remove-Item $tmp -Force -ErrorAction SilentlyContinue }
  return @{ code = $code; out = $out; err = $out }
}

# ssh-keygen -Y verify needs OpenSSH >= 8.1 (Windows 10 1809+/11 ship it as an optional feature).
function UT-Can-Verify([string]$keygen) {
  $dir = Split-Path $keygen -Parent
  $ssh = Join-Path $dir 'ssh.exe'
  if (Test-Path $ssh) {
    try {
      $r = UT-Run $ssh '-V' ''
      $m = [regex]::Match(($r.err + $r.out), 'OpenSSH_(\d+)\.(\d+)')
      if ($m.Success) { $maj = [int]$m.Groups[1].Value; $min = [int]$m.Groups[2].Value; if ($maj -lt 8 -or ($maj -eq 8 -and $min -lt 1)) { return $false } }
    } catch {}
  }
  return $true
}

function UT-Get([string]$url, [string]$dest) {
  try { Invoke-WebRequest -Uri $url -OutFile $dest -UseBasicParsing -TimeoutSec 60 | Out-Null; return ((Test-Path $dest) -and ((Get-Item $dest).Length -gt 0)) }
  catch { return $false }
}

function UT-Verify-Index([string]$Tag, [string]$StateDir) {
  $global:UT_IdxFiles = @{}; $global:UT_IdxSeq = 0
  $repo = if ($env:UT_REPO) { $env:UT_REPO } else { 'ut4-hub/ut4-install' }
  $rel  = if ($env:UT_RELEASE_BASE) { $env:UT_RELEASE_BASE } else { "https://github.com/$repo/releases/download" }
  $work = Join-Path ([IO.Path]::GetTempPath()) ("utidx." + [guid]::NewGuid().ToString('N'))
  New-Item -ItemType Directory -Force -Path $work | Out-Null
  try {
    $idx = Join-Path $work 'release-index.json'; $sig = "$idx.sig"; $got = $false
    $bases = @($rel); if ($env:UT_MIRROR_BASE) { $bases += $env:UT_MIRROR_BASE }   # GitHub first, mirror only as fallback
    foreach ($b in $bases) {
      Remove-Item $idx, $sig -Force -ErrorAction SilentlyContinue
      if ((UT-Get "$b/$Tag/release-index.json" $idx) -and (UT-Get "$b/$Tag/release-index.json.sig" $sig)) { $got = $true; break }
    }
    if (-not $got) { return (UT-Unsigned "$Tag has no signed release index") }
    $kg = UT-Find-SshKeygen
    if (-not $kg -or -not (UT-Can-Verify $kg)) { return (UT-Unsigned "ssh-keygen (OpenSSH >= 8.1, Windows optional feature 'OpenSSH Client') not available to verify $Tag") }
    if (-not $env:UT_ALLOWED_SIGNERS -or -not (Test-Path $env:UT_ALLOWED_SIGNERS)) { return (UT-Unsigned "no trusted signing key available (UT_ALLOWED_SIGNERS)") }
    if ((Get-Item $idx).Length -gt 1048576) { UT-SigErr "release index for $Tag is implausibly large"; return 1 }

    $r = UT-Run $kg ("-Y verify -f `"$($env:UT_ALLOWED_SIGNERS)`" -I ut4-release -n ut4-release -s `"$sig`"") $idx
    if ($r.code -ne 0) { UT-SigErr "SIGNATURE INVALID for $Tag release index - not published by us. Refusing to continue."; return 1 }

    $j = [IO.File]::ReadAllText($idx) | ConvertFrom-Json
    if ($j.tag -ne $Tag) { UT-SigErr "signed index is for '$($j.tag)', not '$Tag' (replayed index?)"; return 1 }
    if (-not $j.sequence -or -not $j.expires_epoch) { UT-SigErr "signed index for $Tag is malformed"; return 1 }
    $now = if ($env:UT_NOW) { [int64]$env:UT_NOW } else { [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() }
    if ($now -ge [int64]$j.expires_epoch) { UT-SigErr "signed index for $Tag EXPIRED (expires_epoch=$($j.expires_epoch)) - refusing to continue"; return 1 }
    $seq = [int64]$j.sequence
    if ($StateDir) {
      $sf = Join-Path $StateDir "seq-$Tag"; $last = 0
      if (Test-Path $sf) { try { $last = [int64]((Get-Content $sf -Raw).Trim()) } catch { $last = 0 } }
      if ($seq -lt $last) { UT-SigErr "ROLLBACK: $Tag index sequence $seq is lower than the last one seen ($last) - refusing to continue"; return 1 }
      try { New-Item -ItemType Directory -Force -Path $StateDir | Out-Null; Set-Content -Path $sf -Value "$seq" -Encoding ascii } catch { Write-Host "!   could not record sequence for anti-rollback" -ForegroundColor Yellow }
    }
    foreach ($f in $j.files) { $global:UT_IdxFiles[[string]$f.name] = @{ sha256 = ([string]$f.sha256).ToLower(); size = [int64]$f.size } }
    $global:UT_IdxSeq = $seq
    return 0
  } finally { Remove-Item -Recurse -Force $work -ErrorAction SilentlyContinue }
}

# UT-Check-File <path> <asset-name>: $true iff it matches the signed sha256 (prints why not).
function UT-Check-File([string]$Path, [string]$Name) {
  $e = $global:UT_IdxFiles[$Name]
  if (-not $e) { UT-SigErr "$Name is not listed in the signed release index"; return $false }
  $got = (Get-FileHash -Algorithm SHA256 -Path $Path).Hash.ToLower()
  if ($got -ne $e.sha256) { UT-SigErr "$Name does not match its signed sha256 (got $got, signed $($e.sha256))"; return $false }
  return $true
}
