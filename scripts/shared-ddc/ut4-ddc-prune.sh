#!/usr/bin/env bash
# Prune the UT4 shared DDC. UE touches (mtime) a file whenever it is read, so mtime == last use.
#  1. delete files unused for MAX_AGE_DAYS
#  2. if the tree is still over CAP_GB, delete least-recently-used files until it is under LOW_GB
# Installed at /usr/local/sbin/ut4-ddc-prune.sh, run daily by /etc/cron.d/ut4-ddc-prune (as pick).
set -u
D=/mnt/nvme/ut4/ddc-shared; MAX_AGE_DAYS=${MAX_AGE_DAYS:-30}; CAP_GB=${CAP_GB:-400}; LOW_GB=${LOW_GB:-320}
[ -d "$D" ] && [ "$(stat -c %U "$D")" = pick ] || { echo "refusing: $D missing"; exit 1; }
exec 9>/var/lock/ut4-ddc-prune.lock; flock -n 9 || exit 0
log() { echo "$(date -Is) $*"; }
before=$(du -sb "$D" | cut -f1)
n=$(find "$D" -type f ! -name .ut4-ddc -mtime +$MAX_AGE_DAYS -print -delete | wc -l)
now=$(du -sb "$D" | cut -f1)
log "age-prune: removed $n files unused >${MAX_AGE_DAYS}d; $((before/1073741824))G -> $((now/1073741824))G"
if [ "$now" -gt $((CAP_GB*1073741824)) ]; then
  target=$((LOW_GB*1073741824)); freed=0; need=$((now-target)); k=0
  while read -r _ sz p; do
    rm -f -- "$p"; freed=$((freed+sz)); k=$((k+1)); [ "$freed" -ge "$need" ] && break
  done < <(find "$D" -type f ! -name .ut4-ddc -printf '%T@ %s %p\n' | sort -n)
  log "cap-prune: over ${CAP_GB}G, removed $k LRU files ($((freed/1073741824))G)"
fi
find "$D" -mindepth 1 -type d -empty -mmin +60 -delete 2>/dev/null
log "done: $(du -sh "$D" | cut -f1) in use"
