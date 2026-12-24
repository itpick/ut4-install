#!/usr/bin/env bash
# Optionally mount the UT4 shared DDC on this Mac. Password comes from the login Keychain
# (service "ut4-ddc-smb", account "ut4ddc"). Silently does nothing when off the LAN.
M="$HOME/mnt/ut4-ddc"; H=192.168.69.2
mount | grep -q " on $M " && { echo "$M already mounted"; exit 0; }
nc -z -G 2 $H 445 2>/dev/null || { echo "UT4 DDC host unreachable; local DDC only"; exit 0; }
PW=$(security find-generic-password -a ut4ddc -s ut4-ddc-smb -w 2>/dev/null) || { echo "no keychain entry"; exit 0; }
mkdir -p "$M"
mount_smbfs -o nobrowse "//ut4ddc:$PW@$H/ut4-ddc" "$M" && echo "mounted $M"
