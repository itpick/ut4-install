#!/usr/bin/env bash
# Optionally mount the UT4 shared DDC on this Mac. Password comes from the login Keychain
# (service "ut4-ddc-smb", account "ut4ddc"). Silently does nothing when off the LAN.
M="$HOME/mnt/ut4-ddc"
# the DDC host (address or name) is a local setting, not in git: $UT_DDC_HOST, or UT_DDC_HOST=... in the git-ignored local/ut4-local.env (template: local/ut4-local.env.example)
HERE="$(cd "$(dirname "$0")" && pwd)"; [ -z "${UT_DDC_HOST:-}" ] && [ -f "$HERE/../../local/ut4-local.env" ] && . "$HERE/../../local/ut4-local.env"
H="${UT_DDC_HOST:-}"; [ -n "$H" ] || { echo "UT_DDC_HOST is not set (env or local/ut4-local.env); local DDC only"; exit 0; }
mount | grep -q " on $M " && { echo "$M already mounted"; exit 0; }
nc -z -G 2 $H 445 2>/dev/null || { echo "UT4 DDC host unreachable; local DDC only"; exit 0; }
PW=$(security find-generic-password -a ut4ddc -s ut4-ddc-smb -w 2>/dev/null) || { echo "no keychain entry"; exit 0; }
mkdir -p "$M"
mount_smbfs -o nobrowse "//ut4ddc:$PW@$H/ut4-ddc" "$M" && echo "mounted $M"
