# ut4-play.ps1 - log in to the UT4 master server and launch the game already signed in.
#
#   .\ut4-play.ps1                        sign in (Credential Manager / prompt) and launch
#   .\ut4-play.ps1 -- open 1.2.3.4:7777   pass the rest of the line to the game
#   .\ut4-play.ps1 --offline              just launch, no login
#   .\ut4-play.ps1 --logout               forget the saved login (and end the server session)
#   .\ut4-play.ps1 --server <url>         master server (default https://ut4.pick.haus)
#   .\ut4-play.ps1 --maps ask|auto|off    check the signed map index at start (default ask)
#   (-offline / -logout / -server also work; extras: --dir <install dir>, --dry-run, --auth seed|exchange)
#
# Flow: refresh token from Windows Credential Manager (or a username/password
# prompt the first time) -> OAuth token -> exchange code -> launch the client with
# the right args -> keep the NEW refresh token. The password is SHA-512 hashed
# before it leaves this script and is never stored.
#
# Windows PowerShell 5.1+. Linux/macOS: ut4-play (bash).
# Docs: https://github.com/ut4-hub/ut4-install/blob/main/docs/PLAY.md
#
# The login-then-launch idea (OAuth password grant -> exchange code -> game args)
# follows https://github.com/jmortley/netcodeplus-launcher (Apache-2.0). No code
# was copied; this is an independent implementation for our master server.

$ErrorActionPreference = 'Stop'
try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 } catch {}

$Server   = if ($env:UT4_PLAY_SERVER) { $env:UT4_PLAY_SERVER } else { 'https://ut4.pick.haus' }
$DirArg   = ''
$Offline  = $false; $Logout = $false; $DryRun = $false
$MapsMode = if ($env:UT4_PLAY_MAPS) { $env:UT4_PLAY_MAPS } else { 'ask' }   # ask | auto | off: new/rebuilt maps from the signed map index
$AuthMode = if ($env:UT4_PLAY_AUTH) { $env:UT4_PLAY_AUTH } else { 'seed' }   # seed | exchange (see docs/PLAY.md)
$AuthSet  = [bool]$env:UT4_PLAY_AUTH       # not set explicitly: 5.9 installs default to exchange (below)
$PreferLine = if ($env:UT_LINE) { $env:UT_LINE } else { '5.8' }   # which default install folder is tried first
$Service  = 'ut4-play'
# The UT4 game client's built-in OAuth client (public; baked into the game and the master's seeded clients).
$ClientId     = '1252412dc7704a9690f6ea4611bc81ee'
$ClientSecret = '2ca0c925b4674852bff92b26f8322434'
$GameArgs = @()

function Die($m)  { [Console]::Error.WriteLine("ut4-play: $m"); exit 1 }
function Warn2($m){ [Console]::Error.WriteLine("ut4-play: warning: $m") }
function Info($m) { [Console]::Error.WriteLine("ut4-play: $m") }

# Mask anything token-shaped (long hex runs) and known secret fields.
function Redact([string]$s) {
  $s = [regex]::Replace($s, '("(access_token|refresh_token|code|password|exchange_code)"\s*:\s*")[^"]+', '$1<redacted>')
  $s = [regex]::Replace($s, '(AUTH_PASSWORD=|LastEpicRememberMeToken=|Token_[A-Za-z0-9_]*=|refresh_token=|password=|exchange_code=)[^ ,&]+', '$1<redacted>')
  [regex]::Replace($s, '[0-9a-fA-F]{40,}', '<redacted>')
}
function Dbg($m) { if ($env:UT4_PLAY_DEBUG -eq '1') { [Console]::Error.WriteLine('ut4-play[debug]: ' + (Redact $m)) } }

# ---- args (GNU or PowerShell style; everything after -- goes to the game) ----
$i = 0
while ($i -lt $args.Count) {
  $a = [string]$args[$i]
  switch -regex ($a.ToLower()) {
    '^--?logout$'   { $Logout = $true }
    '^--?offline$'  { $Offline = $true }
    '^--?dry-?run$' { $DryRun = $true }
    '^--?maps$'     { $i++; if ($i -ge $args.Count) { Die '--maps needs ask|auto|off' }; $MapsMode = [string]$args[$i] }
    '^--?server$'   { $i++; if ($i -ge $args.Count) { Die '--server needs a URL' }; $Server = [string]$args[$i] }
    '^--?dir$'      { $i++; if ($i -ge $args.Count) { Die '--dir needs a path' };   $DirArg = [string]$args[$i] }
    '^--?auth$'     { $i++; if ($i -ge $args.Count) { Die '--auth needs seed|exchange' }; $AuthMode = [string]$args[$i]; $AuthSet = $true }
    '^--?line$'     { $i++; if ($i -ge $args.Count) { Die '--line needs 5.8|5.9' }; $PreferLine = [string]$args[$i] }
    '^--?(h|help)$' { Get-Content $MyInvocation.MyCommand.Path | Select-Object -Skip 1 -First 14 | ForEach-Object { $_ -replace '^# ?','' }; exit 0 }
    '^--$'          { if ($i + 1 -lt $args.Count) { $GameArgs = @($args[($i + 1)..($args.Count - 1)] | ForEach-Object { [string]$_ }) }; $i = $args.Count }
    default         {
      # PowerShell itself swallows the first bare '--', so the game's arguments can arrive without it:
      # the first token that isn't one of ours (and isn't a mistyped --option) starts the game args.
      if ($a.StartsWith('--')) { Die "unknown option: $a (game arguments go after --)" }
      $GameArgs = @($args[$i..($args.Count - 1)] | ForEach-Object { [string]$_ }); $i = $args.Count
    }
  }
  $i++
}
$Server = $Server.TrimEnd('/')
if ($Server -notmatch '^https?://') { $Server = "https://$Server" }
if ($AuthMode -notin 'seed','exchange') { Die '--auth must be seed or exchange' }
if ($MapsMode -notin 'ask','auto','off') { Die '--maps must be ask, auto or off' }

# ---- locate game ----
function Find-Game {
  $here = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
  $d1 = Join-Path $env:USERPROFILE 'UnrealTournament58'; $d2 = Join-Path $env:USERPROFILE 'UnrealTournament59'
  if ($PreferLine -in '5.9','59') { $d1, $d2 = $d2, $d1 }
  foreach ($d in @($DirArg, $env:UT_DIR, $here, $d1, $d2)) {
    if (-not $d) { continue }
    foreach ($rel in 'UnrealTournament\Binaries\Win64\UnrealTournament-Win64-Shipping.exe',
                     'WindowsNoEditor\UnrealTournament\Binaries\Win64\UnrealTournament-Win64-Shipping.exe',
                     'UnrealTournament\Binaries\Win64\UnrealTournament.exe') {   # UE 5.9 layout (docs/RELEASE-5.9.md)
      $p = Join-Path $d $rel
      if (Test-Path -LiteralPath $p) { return $p }
    }
    # any <dir>\...\Binaries\Win64 below the install dir (same layout the installer searches)
    $hit = Get-ChildItem -Path $d -Recurse -Depth 4 -Filter 'UnrealTournament-Win64-Shipping.exe' -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($hit) { return $hit.FullName }
  }
  return $null
}

# ---- credential store: Windows Credential Manager (CredRead/CredWrite), DPAPI file as fallback ----
$script:CredOk = $true
try {
  if (-not ('UT4Cred' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Text;
public static class UT4Cred {
  [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
  struct CREDENTIAL {
    public UInt32 Flags; public UInt32 Type; public string TargetName; public string Comment;
    public System.Runtime.InteropServices.ComTypes.FILETIME LastWritten;
    public UInt32 CredentialBlobSize; public IntPtr CredentialBlob; public UInt32 Persist;
    public UInt32 AttributeCount; public IntPtr Attributes; public string TargetAlias; public string UserName;
  }
  [DllImport("advapi32.dll", SetLastError = true, CharSet = CharSet.Unicode)] static extern bool CredWrite(ref CREDENTIAL c, UInt32 flags);
  [DllImport("advapi32.dll", SetLastError = true, CharSet = CharSet.Unicode)] static extern bool CredRead(string target, UInt32 type, UInt32 flags, out IntPtr cred);
  [DllImport("advapi32.dll", SetLastError = true, CharSet = CharSet.Unicode)] static extern bool CredDelete(string target, UInt32 type, UInt32 flags);
  [DllImport("advapi32.dll")] static extern void CredFree(IntPtr p);
  public static int Write(string target, string user, string secret) {
    byte[] b = Encoding.Unicode.GetBytes(secret);
    IntPtr blob = Marshal.AllocHGlobal(b.Length);
    try {
      Marshal.Copy(b, 0, blob, b.Length);
      CREDENTIAL c = new CREDENTIAL();
      c.Type = 1; c.TargetName = target; c.UserName = user; c.Persist = 2; // GENERIC, LOCAL_MACHINE
      c.CredentialBlobSize = (UInt32)b.Length; c.CredentialBlob = blob;
      return CredWrite(ref c, 0) ? 0 : Marshal.GetLastWin32Error();
    } finally { Marshal.FreeHGlobal(blob); }
  }
  // returns "user\tsecret" or null
  public static string Read(string target) {
    IntPtr p;
    if (!CredRead(target, 1, 0, out p)) return null;
    try {
      CREDENTIAL c = (CREDENTIAL)Marshal.PtrToStructure(p, typeof(CREDENTIAL));
      byte[] b = new byte[c.CredentialBlobSize];
      Marshal.Copy(c.CredentialBlob, b, 0, b.Length);
      return c.UserName + "\t" + Encoding.Unicode.GetString(b);
    } finally { CredFree(p); }
  }
  public static bool Delete(string target) { return CredDelete(target, 1, 0); }
}
'@
  }
} catch { $script:CredOk = $false }

$CredTarget = "$Service`:$Server"
$FallbackDir = Join-Path $env:APPDATA 'ut4-play'
$FallbackFile = Join-Path $FallbackDir (([regex]::Replace($Server, '[^A-Za-z0-9]', '_')) + '.dpapi')

function Cred-Get {   # returns @(user, token) or $null
  if ($script:CredOk -and $env:UT4_PLAY_STORE -ne 'file') {
    $r = [UT4Cred]::Read($CredTarget)
    if ($r) { $p = $r.Split("`t", 2); if ($p[1]) { return $p } }
  }
  if (Test-Path -LiteralPath $FallbackFile) {
    try {
      Add-Type -AssemblyName System.Security
      $enc = [IO.File]::ReadAllBytes($FallbackFile)
      $txt = [Text.Encoding]::UTF8.GetString([Security.Cryptography.ProtectedData]::Unprotect($enc, $null, 'CurrentUser'))
      $p = $txt.Split("`t", 2); if ($p[1]) { return $p }
    } catch {}
  }
  return $null
}
function Cred-Put([string]$user, [string]$token) {
  if ($script:CredOk -and $env:UT4_PLAY_STORE -ne 'file') {
    $rc = [UT4Cred]::Write($CredTarget, $user, $token)
    if ($rc -eq 0) { if (Test-Path -LiteralPath $FallbackFile) { Remove-Item -LiteralPath $FallbackFile -Force -ErrorAction SilentlyContinue }; return }
    Dbg "CredWrite failed (win32 error $rc)"
  }
  try {
    Add-Type -AssemblyName System.Security
    New-Item -ItemType Directory -Force -Path $FallbackDir | Out-Null
    $bytes = [Text.Encoding]::UTF8.GetBytes("$user`t$token")
    [IO.File]::WriteAllBytes($FallbackFile, [Security.Cryptography.ProtectedData]::Protect($bytes, $null, 'CurrentUser'))
    Warn2 "Credential Manager unavailable: saved the refresh token to $FallbackFile (encrypted with DPAPI for your Windows account)."
  } catch {
    Warn2 "could not save the login (no Credential Manager / DPAPI in this session); you will be asked to sign in again next time."
  }
}
function Cred-Del {
  if ($script:CredOk) { [void][UT4Cred]::Delete($CredTarget) }
  if (Test-Path -LiteralPath $FallbackFile) { Remove-Item -LiteralPath $FallbackFile -Force -ErrorAction SilentlyContinue }
}

# ---- HTTP / OAuth ----
function Req([string]$Method, [string]$Path, [string]$Bearer, [string]$Body) {
  $h = @{ Accept = 'application/json' }
  if ($Bearer) { $h['Authorization'] = "bearer $Bearer" }
  else { $h['Authorization'] = 'basic ' + [Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes("${ClientId}:${ClientSecret}")) }
  $p = @{ Uri = "$Server$Path"; Method = $Method; Headers = $h; UseBasicParsing = $true; TimeoutSec = 30 }
  if ($Body) { $p['Body'] = $Body; $p['ContentType'] = 'application/x-www-form-urlencoded' }
  Dbg "$Method $Server$Path"
  $res = [pscustomobject]@{ Code = 0; Body = ''; Json = $null }
  try {
    $r = Invoke-WebRequest @p
    $res.Code = [int]$r.StatusCode; $res.Body = [string]$r.Content
  } catch {
    $resp = $_.Exception.Response
    if ($resp) {
      $res.Code = [int]$resp.StatusCode
      try { $sr = New-Object IO.StreamReader($resp.GetResponseStream()); $res.Body = $sr.ReadToEnd(); $sr.Close() } catch {}
    } else { $res.Code = 0; $res.Body = $_.Exception.Message }
  }
  try { if ($res.Body) { $res.Json = $res.Body | ConvertFrom-Json } } catch {}
  Dbg "-> $($res.Code) $($res.Body)"
  return $res
}
function ErrMsg($r) { if ($r.Json -and $r.Json.errorMessage) { [string]$r.Json.errorMessage } else { "HTTP $($r.Code)" } }
function UrlEnc([string]$s) { [Uri]::EscapeDataString($s) }
function Sha512Hex([string]$s) {
  $sha = [Security.Cryptography.SHA512]::Create()
  try { ([BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($s))) -replace '-', '').ToLower() } finally { $sha.Dispose() }
}
function Grant-Refresh([string]$rt)        { Req POST '/account/api/oauth/token' '' "grant_type=refresh_token&refresh_token=$(UrlEnc $rt)" }
function Grant-Password([string]$u,[string]$h) { Req POST '/account/api/oauth/token' '' "grant_type=password&username=$(UrlEnc $u)&password=$h" }
function Grant-Exchange([string]$c)        { Req POST '/account/api/oauth/token' '' "grant_type=exchange_code&exchange_code=$(UrlEnc $c)" }

# ---- logout ----
if ($Logout) {
  $c = Cred-Get
  if ($c) {
    $r = Grant-Refresh $c[1]
    if ($r.Code -eq 200 -and $r.Json.access_token) {
      $k = Req DELETE "/account/api/oauth/sessions/kill/$($r.Json.access_token)" $r.Json.access_token ''
      Info "ended the session on $Server"
    }
  }
  Cred-Del
  Info "logged out of $Server (saved login removed)"
  exit 0
}

# ---- launch ----
$Game = Find-Game
# UE 5.9 clients honour -AUTH_TYPE=exchangecode: use it unless --auth / UT4_PLAY_AUTH said otherwise.
# The installers write <install dir>\.ut-line (walk up from <dir>\UnrealTournament\Binaries\Win64\<exe>).
if ($Game -and -not $AuthSet) {
  $dd = $Game
  for ($n = 0; $n -lt 6; $n++) {
    $dd = Split-Path -Parent $dd; if (-not $dd) { break }
    $lf = Join-Path $dd '.ut-line'
    if (Test-Path -LiteralPath $lf) { if (((Get-Content -LiteralPath $lf -Raw) -replace '\s','') -eq '5.9') { $AuthMode = 'exchange' }; break }
  }
}
if (-not $Game -and -not $env:UT4_PLAY_GAME_CMD -and -not $DryRun) {
  Die 'UT4 install not found. Set UT_DIR or pass --dir <install dir> (default %USERPROFILE%\UnrealTournament58, else ...59).'
}
function Quote-Arg([string]$a) { if ($a -match '[\s"]') { '"' + ($a -replace '"', '\"') + '"' } else { $a } }
function Launch([string[]]$extra) {
  $all = @($extra | Where-Object { $_ }) + $GameArgs
  $exe = if ($env:UT4_PLAY_GAME_CMD) { $env:UT4_PLAY_GAME_CMD } else { $Game }
  if ($DryRun) {
    $shown = ($all | ForEach-Object { Redact (Quote-Arg $_) }) -join ' '
    Info "would launch: $exe $shown"
    return
  }
  $line = ($all | ForEach-Object { Quote-Arg $_ }) -join ' '
  if ($line) { Start-Process -FilePath $exe -ArgumentList $line -WorkingDirectory (Split-Path $exe) }
  else       { Start-Process -FilePath $exe -WorkingDirectory (Split-Path $exe) }
}

# ---- map check: compare the installed maps with the SIGNED map index (see ut4-play for the same logic) ----
# New or rebuilt maps are listed in one line and fetched after a yes (-maps auto: without asking). Offline, no verifier,
# no signed index, no console, any error: carry on and start the game. Only files named in the signed index are written
# (<name>.part first, sha256 checked, then renamed); nothing else is touched. Both pak folders are compared:
# Content\Paks (installer) and Saved\Paks\DownloadedPaks.
function Maps-Check {
  if ($MapsMode -eq 'off' -or -not $Game) { return }
  try {
    $idir = $null; $d = Split-Path $Game
    for ($n = 0; $n -lt 7 -and $d; $n++) { if (Test-Path -LiteralPath (Join-Path $d '.ut-line')) { $idir = $d; break }; $d = Split-Path $d }
    if (-not $idir) { return }
    if (Test-Path -LiteralPath (Join-Path $idir '.ut-maps-off')) { return }
    $lib = Join-Path $idir '.ut-verify.ps1'; $signers = Join-Path $idir '.ut-allowed-signers'
    if (-not (Test-Path -LiteralPath $lib) -or -not (Test-Path -LiteralPath $signers)) { Dbg 'map check: no verifier in the install dir'; return }
    $line = ((Get-Content -LiteralPath (Join-Path $idir '.ut-line') -Raw) -replace '\s', '')
    $tag = if ($line -in '5.9', '59') { 'maps-win-v2' } else { 'maps-win-v1' }
    $repo = if ($env:UT_REPO) { $env:UT_REPO } else { 'ut4-hub/ut4-install' }
    $base = if ($env:UT_RELEASE_BASE) { $env:UT_RELEASE_BASE } else { "https://github.com/$repo/releases/download" }
    if (-not $env:UT_RELEASE_BASE) {
      try { Invoke-WebRequest -Uri 'https://github.com' -Method Head -UseBasicParsing -TimeoutSec 5 | Out-Null } catch { Dbg 'map check: offline, skipped'; return }
    }
    $pakdir = Get-ChildItem -Path $idir -Recurse -Directory -ErrorAction SilentlyContinue | Where-Object { $_.FullName -match 'Content\\Paks$' } | Select-Object -First 1
    if (-not $pakdir) { return }
    $dirs = @($pakdir.FullName) + @(Get-ChildItem -Path $idir -Recurse -Directory -ErrorAction SilentlyContinue | Where-Object { $_.FullName -match 'Saved\\Paks\\DownloadedPaks$' } | ForEach-Object { $_.FullName })
    if ($env:LOCALAPPDATA) { $x = Join-Path $env:LOCALAPPDATA 'UnrealTournament\Saved\Paks\DownloadedPaks'; if (Test-Path -LiteralPath $x) { $dirs += $x } }

    . $lib
    $env:UT_ALLOWED_SIGNERS = $signers; $env:UT_REQUIRE_SIGNATURE = '0'
    $rc = @(& { UT-Verify-Index $tag (Join-Path $idir '.ut-seq') } 6>$null 2>$null)[-1]
    if ($rc -eq 1) { Warn2 "the signed map index for $tag could not be verified - maps left alone"; return }
    if ($rc -ne 0) { Dbg "map check: no usable signed index ($rc)"; return }

    $names = @($global:UT_IdxFiles.Keys | Where-Object { $_ -match '^[A-Za-z0-9._+-]+\.pak$' } | Sort-Object)
    # opted out of maps (installer -NoMaps) if no index pak is in Content\Paks at all
    if (-not ($names | Where-Object { Test-Path -LiteralPath (Join-Path $pakdir.FullName $_) } | Select-Object -First 1)) { Dbg 'map check: no maps installed, skipped'; return }

    $cacheFile = Join-Path $idir '.ut-map-hashes'; $cache = @{}
    if (Test-Path -LiteralPath $cacheFile) { foreach ($l in (Get-Content -LiteralPath $cacheFile)) { $f = $l -split "`t"; if ($f.Count -eq 4) { $cache[$f[0]] = $f } } }
    $todo = New-Object System.Collections.ArrayList
    foreach ($name in $names) {
      $e = $global:UT_IdxFiles[$name]; $found = $false
      foreach ($dir in $dirs) {
        $p = Join-Path $dir $name
        if (-not (Test-Path -LiteralPath $p)) { continue }
        $found = $true; $fi = Get-Item -LiteralPath $p
        if ($fi.Length -ne $e.size) { [void]$todo.Add(@('upd', $name, $p, $e.size)); continue }
        $mt = [string]$fi.LastWriteTimeUtc.Ticks; $c = $cache[$p]
        if ($c -and $c[1] -eq [string]$fi.Length -and $c[2] -eq $mt) { $got = $c[3] }
        else { $got = (Get-FileHash -Algorithm SHA256 -LiteralPath $p).Hash.ToLower(); $cache[$p] = @($p, [string]$fi.Length, $mt, $got) }
        if ($got -ne $e.sha256) { [void]$todo.Add(@('upd', $name, $p, $e.size)) }
      }
      if (-not $found) { [void]$todo.Add(@('new', $name, (Join-Path $pakdir.FullName $name), $e.size)) }
    }
    $save = { try { ($cache.Values | ForEach-Object { $_ -join "`t" }) | Set-Content -LiteralPath $cacheFile -Encoding ascii } catch {} }
    & $save
    if ($todo.Count -eq 0) { Dbg 'map check: all maps current'; return }
    $nNew = @($todo | Where-Object { $_[0] -eq 'new' }).Count; $nUpd = $todo.Count - $nNew
    $bytes = ($todo | ForEach-Object { [int64]$_[3] } | Measure-Object -Sum).Sum
    $sample = (($todo | ForEach-Object { ($_[1] -replace '-(Recovered-)?(Linux|Mac|Windows)NoEditor\.pak$', '') -replace '\.pak$', '' } | Sort-Object -Unique | Select-Object -First 4) -join ' ')
    $size = if ($bytes -ge 1GB) { '{0:N1} GB' -f ($bytes / 1GB) } else { '{0} MB' -f [math]::Ceiling($bytes / 1MB) }
    $msg = "$nNew new and $nUpd updated map(s) are available ($size): $sample ..."
    if ($DryRun) { Info "maps: $msg (dry run: not downloading)"; return }
    $go = $true
    if ($MapsMode -ne 'auto') {
      if (-not [Console]::IsInputRedirected) {
        $ans = Read-Host "ut4-play: $msg`nut4-play: download now? [Y/n/never]"
        if ($ans -match '^(never)$') { Set-Content -LiteralPath (Join-Path $idir '.ut-maps-off') -Value '1' -Encoding ascii; Info "map check turned off (delete $idir\.ut-maps-off to turn it on again)"; $go = $false }
        elseif ($ans -and $ans -notmatch '^(y|yes)$') { $go = $false }
      } else { Info "maps: $msg Run ut4-play.ps1 -maps auto to fetch them."; $go = $false }
    } else { Info "maps: $msg" }
    if (-not $go) { return }
    $i = 0; $fails = 0
    foreach ($t in $todo) {
      $i++; $name = $t[1]; $dest = $t[2]; $part = "$dest.part"
      Info "maps [$i/$($todo.Count)] $name"
      $ok = $false
      foreach ($try in 1, 2) {
        if ($try -eq 2) { Remove-Item -LiteralPath $part -Force -ErrorAction SilentlyContinue }
        & curl.exe -fL --connect-timeout 10 --speed-limit 65536 --speed-time 45 -C - -o $part "$base/$tag/$name" 2>$null | Out-Null
        if ($LASTEXITCODE -eq 0 -and (Test-Path -LiteralPath $part) -and (& { UT-Check-File $part $name } 6>$null 2>$null)) { $ok = $true; break }
      }
      if ($ok) {
        Move-Item -LiteralPath $part -Destination $dest -Force
        $fi = Get-Item -LiteralPath $dest; $cache[$dest] = @($dest, [string]$fi.Length, [string]$fi.LastWriteTimeUtc.Ticks, $global:UT_IdxFiles[$name].sha256)
      } else { Remove-Item -LiteralPath $part -Force -ErrorAction SilentlyContinue; $fails++ }
    }
    & $save
    if ($fails) { Warn2 "$fails map(s) could not be fetched or failed the signed check; they stay as they were" } else { Info 'maps: up to date' }
  } catch { Dbg "map check failed: $($_.Exception.Message)" }
}

if (-not $Offline) { Maps-Check }

if ($Offline) { Launch @(); exit 0 }

# ---- login ----
$user = $null; $r = $null
$c = Cred-Get
if ($c) {
  $user = $c[0]
  $r = Grant-Refresh $c[1]
  if ($r.Code -ne 200) {
    if ($r.Code -eq 0) { Die "cannot reach ${Server}: $($r.Body) (use --offline to play without logging in)" }
    Info "saved login for $user is no longer valid ($(ErrMsg $r)); please sign in again."
    Cred-Del; $r = $null
  }
}
if (-not $r) {
  if ([Console]::IsInputRedirected) {   # piped / scripted: plain lines on stdin
    [Console]::Error.Write("UT4 login for $Server`nUsername: ")
    $user = [Console]::In.ReadLine()
    if (-not $user) { Die 'no username given' }
    $pw = [Console]::In.ReadLine()
  } else {
    $user = Read-Host "UT4 login for $Server`nUsername"
    if (-not $user) { Die 'no username given' }
    $sec = Read-Host 'Password' -AsSecureString
    $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec)
    try { $pw = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr) } finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
  }
  if (-not $pw) { Die 'no password given' }
  $hash = Sha512Hex $pw; $pw = $null
  $r = Grant-Password $user $hash; $hash = $null
  if ($r.Code -ne 200) { if ($r.Code -eq 0) { Die "cannot reach ${Server}: $($r.Body)" }; Die "login failed: $(ErrMsg $r)" }
}
$access = [string]$r.Json.access_token; $refresh = [string]$r.Json.refresh_token
if (-not $access -or -not $refresh) { Die 'server did not return tokens' }
# Refresh tokens rotate on use: save the new one right away so a failed launch can't lose it.
Cred-Put $user $refresh
$dn = if ($r.Json.displayName) { $r.Json.displayName } else { $user }
Info "signed in as $dn"

$x = Req GET '/account/api/oauth/exchange' $access ''
if ($x.Code -ne 200 -or -not $x.Json.code) { Die "could not get an exchange code: $(ErrMsg $x)" }
$code = [string]$x.Json.code

if ($AuthMode -eq 'exchange') {
  # Needs a client that understands -AUTH_TYPE=exchangecode (see docs/PLAY.md).
  Launch @("-AUTH_LOGIN=$user", "-AUTH_PASSWORD=$code", '-AUTH_TYPE=exchangecode',
           "-ini:GameUserSettings:[OnlineSubsystemUT]:MasterServerOverride=$Server")
} else {
  # Works with today's client: trade the code for a *separate* game session and hand the game its
  # refresh token through the client's own "remember me" settings (-ini: overrides them for this run only).
  $g = Grant-Exchange $code
  if ($g.Code -ne 200 -or -not $g.Json.refresh_token) { Die "could not open a game session: $(ErrMsg $g)" }
  if ($user.Contains(',')) { Die 'usernames containing a comma are not supported in seed mode' }
  $ep = [regex]::Replace($Server, '[^A-Za-z0-9]', '_')
  $t = [string]$g.Json.refresh_token
  Launch @("-ini:GameUserSettings:[OnlineSubsystemUT]:MasterServerOverride=$Server,[UT.RememberMe]:LastEpicIDLogin=$user,[UT.RememberMe]:LastEpicRememberMeToken=$t,[UT.RememberMe]:Login_$ep=$user,[UT.RememberMe]:Token_$ep=$t")
}
