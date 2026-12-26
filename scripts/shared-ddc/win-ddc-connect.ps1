# Connects the UT4 shared DDC share (optional; never fails the build).
# Password lives in C:\ut4\ddc-pass.txt (NTFS ACL: builder + Administrators + SYSTEM only). DPAPI is unavailable in SSH/service sessions.
$ErrorActionPreference = 'SilentlyContinue'
# the DDC host is a local setting, not in git: $env:UT_DDC_HOST, or the first line of C:\ut4\ddc-host.txt (next to ddc-pass.txt)
$h = $env:UT_DDC_HOST; if (-not $h) { $h = (Get-Content 'C:\ut4\ddc-host.txt' -TotalCount 1).Trim() }
if (-not $h) { Write-Host "UT_DDC_HOST not set (env or C:\ut4\ddc-host.txt); using local DDC only"; return }
$unc = "\\$h\ut4-ddc"
if (-not (Test-Path $unc)) {
  $p = (Get-Content 'C:\ut4\ddc-pass.txt' -Raw).Trim()
  if ($p) { net use $unc /user:ut4ddc $p /persistent:no | Out-Null }
}
if (Test-Path $unc) { ${env:UE-SharedDataCachePath} = $unc; Write-Host "UT4 shared DDC: $unc" } else { Write-Host "UT4 shared DDC unreachable; using local DDC only" }
