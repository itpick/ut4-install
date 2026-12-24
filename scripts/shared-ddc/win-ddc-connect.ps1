# Connects the UT4 shared DDC share (optional; never fails the build).
# Password lives in C:\ut4\ddc-pass.txt (NTFS ACL: builder + Administrators + SYSTEM only). DPAPI is unavailable in SSH/service sessions.
$ErrorActionPreference = 'SilentlyContinue'
$unc = '\\192.168.69.2\ut4-ddc'
if (-not (Test-Path $unc)) {
  $p = (Get-Content 'C:\ut4\ddc-pass.txt' -Raw).Trim()
  if ($p) { net use $unc /user:ut4ddc $p /persistent:no | Out-Null }
}
if (Test-Path $unc) { ${env:UE-SharedDataCachePath} = $unc; Write-Host "UT4 shared DDC: $unc" } else { Write-Host "UT4 shared DDC unreachable; using local DDC only" }
