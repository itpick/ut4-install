# Helper for UT4-Hub-Installer.exe: download the latest install.ps1 and sanity-check it.
# Usage: powershell -NoProfile -ExecutionPolicy Bypass -File fetch-install.ps1 <url-or-path> <outfile>
# Exit 0 = good copy written to <outfile>; non-zero = download/validation failed (caller falls back to bundled copy).
param([string]$Url, [string]$Out)
$ErrorActionPreference = "Stop"
try {
  try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 } catch {}
  $tmp = "$Out.dl"
  if (Test-Path -LiteralPath $Url) { Copy-Item -LiteralPath $Url -Destination $tmp -Force }
  else { (New-Object Net.WebClient).DownloadFile($Url, $tmp) }
  $t = [IO.File]::ReadAllText($tmp)
  # Minimal validation: not truncated / not an HTML error page, and it is our installer.
  if ($t.Length -lt 20000 -or $t -match '(?i)^\s*<(!doctype|html)' -or $t -notmatch 'ut4-client-win64\.tar\.zst' -or $t -notmatch '\[CmdletBinding\(\)\]') { throw "downloaded script failed validation" }
  Move-Item -LiteralPath $tmp -Destination $Out -Force
  exit 0
} catch {
  Write-Host ("fetch failed: " + $_.Exception.Message)
  exit 1
}
