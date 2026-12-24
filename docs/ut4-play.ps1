# ut4-play.ps1 - log in to the UT4 master server and launch the game already signed in.
#
#   .\ut4-play.ps1                        sign in (Credential Manager / prompt) and launch
#   .\ut4-play.ps1 -- open 1.2.3.4:7777   pass the rest of the line to the game
#   .\ut4-play.ps1 --offline              just launch, no login
#   .\ut4-play.ps1 --logout               forget the saved login (and end the server session)
#   .\ut4-play.ps1 --server <url>         master server (default https://ut4.pick.haus)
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
    '^--?server$'   { $i++; if ($i -ge $args.Count) { Die '--server needs a URL' }; $Server = [string]$args[$i] }
    '^--?dir$'      { $i++; if ($i -ge $args.Count) { Die '--dir needs a path' };   $DirArg = [string]$args[$i] }
    '^--?auth$'     { $i++; if ($i -ge $args.Count) { Die '--auth needs seed|exchange' }; $AuthMode = [string]$args[$i]; $AuthSet = $true }
    '^--?line$'     { $i++; if ($i -ge $args.Count) { Die '--line needs 5.8|5.9' }; $PreferLine = [string]$args[$i] }
    '^--?(h|help)$' { Get-Content $MyInvocation.MyCommand.Path | Select-Object -Skip 1 -First 13 | ForEach-Object { $_ -replace '^# ?','' }; exit 0 }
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
