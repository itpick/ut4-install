#!/bin/bash
# sync-client.sh <platform> <build_tag> <install_dir>
#
# Incrementally sync a UT4 client from the content-addressed store to <install_dir>:
# download ONLY files whose sha256 differs from the installed manifest, pull their
# blocks from release client-<platform>-store, assemble + sha256-verify each file.
#
# jq-free (stock macOS ships none) and bash-3.2 safe (macOS /bin/bash): parses the
# tab-separated manifest.tsv, no associative arrays / mapfile / wait -n / export -f.
# Needs: curl, awk, sort, comm, and sha256sum OR shasum.
set -u
PLAT="${1:?platform}"; BUILD_TAG="${2:?build_tag}"; DEST="${3:?install_dir}"
REPO="${UT_REPO:-ut4-hub/ut4-install}"
STORE_TAG="client-${PLAT}-store"
# UE 5.9 line: client-<plat>-59-<channel> builds live in their own block store (docs/RELEASE-5.9.md)
case "$BUILD_TAG" in client-"${PLAT}"-59-*) STORE_TAG="client-${PLAT}-store-59" ;; esac
DLBASE="${UT_RELEASE_BASE:-https://github.com/$REPO/releases/download}"   # UT_RELEASE_BASE: test hook (file:// ok)
PAR="${UT_PAR:-6}"
UT_STALLF="${UT_STALLF:-$DEST/.ut-stall}"; rm -f "$UT_STALLF"
# -- download stall protection (docs/RELEASE-5.9.md) -------------------------------------------------------------
# GitHub sometimes serves a connection at ~25 KB/s for hours while a fresh one runs at 30 MB/s. dl() aborts a transfer
# slower than UT_MIN_SPEED bytes/s for UT_STALL_TIME seconds and retries on a new connection (resuming with -C -); if
# that still fails it makes ONE final plain attempt with no speed limit, so genuinely slow links still finish.
# UT_MIN_SPEED=0 turns the protection off. A stall abort leaves a marker so callers halve their parallelism.
UT_MIN_SPEED="${UT_MIN_SPEED:-65536}"; UT_STALL_TIME="${UT_STALL_TIME:-45}"
dl() {   # dl <curl args...>
  local n=0 rc
  if [ "$UT_MIN_SPEED" -gt 0 ] 2>/dev/null; then
    while [ "$n" -lt 6 ]; do
      curl "$@" --retry 2 --retry-delay 2 --speed-limit "$UT_MIN_SPEED" --speed-time "$UT_STALL_TIME"; rc=$?
      [ "$rc" = 0 ] && return 0
      [ "$rc" = 28 ] || break                     # not a stall abort (HTTP error, DNS, ...): go straight to the plain attempt
      : > "$UT_STALLF" 2>/dev/null || true        # any stall abort: callers halve their parallelism
      n=$((n + 1))
    done
  fi
  curl "$@" --retry 3 --retry-delay 2
}
# Optional self-hosted mirror (CDN/origin) tried first for the manifest + every block, with
# GitHub as the backup/source of truth (ut4-install#23). Off by default: empty = zero behavior
# change. Layout must mirror GitHub Releases exactly: $UT_MIRROR_BASE/<tag>/<asset>.
MIRROR_BASE="${UT_MIRROR_BASE:-}"
TMP=$(mktemp -d); trap 'rm -rf "$TMP"; ut_idx_cleanup 2>/dev/null' EXIT
CACHE="$DEST/.blockcache"
LOCAL="$DEST/.installed-manifest.tsv"
TAB=$(printf '\t')

# ---- progress UI: a phase title + bar by default; the verbose per-step log is hidden
# unless UT_DETAILS/the shared $UT_STATEF says otherwise. The installer's key-watcher
# flips $UT_STATEF live (press 'd'); we just read it, so the toggle is sticky here too. ----
BLUE=$'\033[1;34m'; GREEN=$'\033[1;32m'; DIM=$'\033[2m'; NC=$'\033[0m'
UT_STATEF="${UT_STATEF:-$DEST/.ut-details}"
[ -f "$UT_STATEF" ] || printf '%s' "${UT_DETAILS:-0}" > "$UT_STATEF" 2>/dev/null || true
UT_PHASE=""; _BARW=30
is_detail(){ [ "$(cat "$UT_STATEF" 2>/dev/null)" = 1 ]; }
phase(){ UT_PHASE="$1"
  if is_detail; then printf '\n%s==>%s %s\n' "$BLUE" "$NC" "$1"
  else printf '\n%s%s%s  %spress d for details%s\n' "$BLUE" "$1" "$NC" "$DIM" "$NC"; fi; }
prog(){ is_detail && return 0
  local pct="${1:-0}" f i bar=""
  [ "$pct" -lt 0 ] 2>/dev/null && pct=0; [ "$pct" -gt 100 ] 2>/dev/null && pct=100
  f=$(( pct * _BARW / 100 ))
  for ((i=0;i<_BARW;i++)); do if [ "$i" -lt "$f" ]; then bar="${bar}#"; else bar="${bar}."; fi; done
  printf '\r  %s[%s]%s %3d%%  %s\033[K' "$GREEN" "$bar" "$NC" "$pct" "${2:-}"; }
detail(){ is_detail && printf '%s[%s] %s%s\n' "$DIM" "$(date +%T)" "$*" "$NC"; return 0; }

# sha256sum (GNU, and /sbin on macOS 14+) or openssl are ~5x faster than perl-based shasum,
# which matters when hashing ~10-18 GB; shasum stays the last resort.
sha256of(){ if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1
  elif command -v openssl >/dev/null 2>&1; then openssl dgst -sha256 "$1" | awk '{print $NF}'
  else shasum -a 256 "$1" | awk '{print $1}'; fi; }
# A cached block is valid iff it hashes to its own name (blocks are content-addressed). Split
# parts are named <filesha>.part-xx (not verifiable by name) -> accept if non-empty; the
# assembled file's sha256 (step 5) is the backstop for those. This catches truncated/corrupt
# downloads that are non-empty but short, which would otherwise assemble into a bad file.
block_valid(){ [ -s "$1" ] || return 1; case "$2" in *.part-*) return 0;; *) [ "$(sha256of "$1")" = "$2" ];; esac; }

command -v curl >/dev/null 2>&1 || { echo "X curl is required"; exit 1; }
mkdir -p "$DEST" "$CACHE"

# Signed release index (docs/SIGNING.md). The signature library sits next to this script (the
# installer fetches both); if an older installer didn't, fetch it here. Without the library or
# a trust anchor (UT_ALLOWED_SIGNERS, exported by the installer) soft mode just warns.
SIG_LIB=0; SIG_PATH=""
for _l in "$(dirname "$0")/ut-verify.sh" "$DEST/.ut-verify.sh"; do
  [ -s "$_l" ] && { SIG_PATH="$_l"; break; }
done
if [ -z "$SIG_PATH" ] && curl -fsSL --connect-timeout 10 "https://raw.githubusercontent.com/$REPO/main/scripts/ut-verify.sh" -o "$DEST/.ut-verify.sh" 2>/dev/null && [ -s "$DEST/.ut-verify.sh" ]; then
  SIG_PATH="$DEST/.ut-verify.sh"
fi
if [ -n "$SIG_PATH" ]; then . "$SIG_PATH"; SIG_LIB=1; else ut_idx_cleanup() { :; }; fi

# 1) fetch the chosen build's manifest (tab-separated: path \t sha256 \t size \t blocks-csv).
# Mirror first (short timeout) if configured, falling back to GitHub.
phase "Checking for updates"
detail "fetching manifest for $BUILD_TAG ..."
got_manifest=0
if [ -n "$MIRROR_BASE" ] && curl -fsSL --connect-timeout 4 -o "$TMP/manifest.tsv" "$MIRROR_BASE/$BUILD_TAG/manifest.tsv" 2>/dev/null && [ -s "$TMP/manifest.tsv" ]; then
  got_manifest=1
fi
[ "$got_manifest" = 1 ] || curl -fsSL "$DLBASE/$BUILD_TAG/manifest.tsv" -o "$TMP/manifest.tsv" || { echo "X no manifest.tsv at $BUILD_TAG"; exit 1; }
# 1b) verify the signed release index and pin the manifest to it. Anything signed-but-wrong
# is fatal in both modes; an unsigned release only warns unless UT_REQUIRE_SIGNATURE=1.
SIGNED=0
if [ "$SIG_LIB" = 1 ]; then
  rc=0; ut_verify_index "$BUILD_TAG" "$DEST/.ut-seq" || rc=$?
  [ "$rc" = 1 ] && exit 3   # 3 = signature/hash failure: the installer must not fall back to another path
  if [ "$rc" = 0 ]; then
    SIGNED=1; echo "OK  release index signature verified (sequence $UT_IDX_SEQ)"
    if ! ut_check_file "$TMP/manifest.tsv" manifest.tsv 2>/dev/null; then
      # a mirror may be stale: retry the manifest straight from GitHub before giving up
      curl -fsSL "$DLBASE/$BUILD_TAG/manifest.tsv" -o "$TMP/manifest.tsv" 2>/dev/null && ut_check_file "$TMP/manifest.tsv" manifest.tsv || { echo "X manifest.tsv does not match the signed index - refusing to continue"; exit 3; }
    fi
  fi
elif [ "${UT_REQUIRE_SIGNATURE:-0}" = 1 ]; then
  echo "X signature verification unavailable (could not load ut-verify.sh) - refusing to continue (UT_REQUIRE_SIGNATURE=1)"; exit 3
else
  echo "! signature library unavailable - continuing WITHOUT signature verification" >&2
fi
NF=$(grep -c . "$TMP/manifest.tsv" | tr -d ' ')
detail "manifest lists $NF files"
prog 5 "$NF files in manifest"

# 2) diff vs the installed manifest -> need.tsv (path \t sha \t blocks-csv \t xbit)
# One awk pass prefixes each manifest row with the sha recorded for that path in the installed
# manifest (instead of one awk scan of it per file). It goes first, "-" when unknown, so an
# empty value can't shift the other fields (read with IFS=tab collapses empty fields).
: > "$TMP/need.tsv"
LOCAL_SRC=/dev/null; [ -f "$LOCAL" ] && LOCAL_SRC="$LOCAL"
awk -F"$TAB" 'FILENAME==ARGV[1] { if ($1 != "") o[$1]=$2; next }
              $1 != "" { print ((($1 in o) && o[$1] != "") ? o[$1] : "-") "\t" $0 }' \
  "$LOCAL_SRC" "$TMP/manifest.tsv" > "$TMP/joined.tsv"
while IFS="$TAB" read -r osha path sha size blocks xbit; do
  [ -n "$path" ] || continue
  [ "$osha" = "-" ] && osha=""
  # Bootstrap: no recorded manifest entry but the file is already on disk (e.g. the user
  # installed via the bulk tarball, or a prior sync was interrupted). Hash the on-disk file
  # so unchanged files are skipped instead of fully re-downloaded.
  if [ -z "$osha" ] && [ -f "$DEST/$path" ]; then osha=$(sha256of "$DEST/$path"); fi
  if [ "$osha" = "$sha" ] && [ -e "$DEST/$path" ]; then
    # Unchanged content, but the exec bit may still be missing (e.g. synced before xbit was
    # restored, or stripped by a copy) - fix it here, since this file won't be re-assembled.
    [ "${xbit:-0}" = 1 ] && [ ! -x "$DEST/$path" ] && chmod +x "$DEST/$path"
    continue
  fi
  printf '%s\t%s\t%s\t%s\n' "$path" "$sha" "$blocks" "${xbit:-0}" >> "$TMP/need.tsv"
done < "$TMP/joined.tsv"
NEED=$(grep -c . "$TMP/need.tsv" 2>/dev/null | tr -d ' '); [ -n "$NEED" ] || NEED=0
detail "need to update $NEED/$NF files"

if [ "$NEED" -gt 0 ]; then
  # 3) unique blocks to fetch (blocks field is comma-separated)
  awk -F"$TAB" '{n=split($3,a,","); for(i=1;i<=n;i++) if(a[i]!="" && a[i]!="-") print a[i]}' "$TMP/need.tsv" | sort -u > "$TMP/blocks.txt"
  NB=$(grep -c . "$TMP/blocks.txt" | tr -d ' '); [ "$NB" -ge 1 ] 2>/dev/null || NB=1
  phase "Downloading UT4"
  detail "fetching $NB unique blocks (parallel x$PAR) ..."

  # 4) parallel download (bash-3.2 safe: no wait -n). Each downloaded block is verified against
  # its content-address; a corrupt/truncated block is dropped and re-fetched (a non-empty but
  # short block would otherwise assemble into a bad file). No -C - resume: we rm a bad partial
  # and pull it fresh rather than risk compounding a corrupt cache entry.
  # Sliding window rather than fixed batches: poll the running curls and start the next block
  # as soon as any one finishes, so a single 1.9 GB part no longer idles the other slots.
  reap_blocks(){  # drop finished pids from $pids, update RUNNING/BDONE
    local p alive=""; RUNNING=0
    for p in $pids; do
      if kill -0 "$p" 2>/dev/null; then alive="$alive $p"; RUNNING=$((RUNNING+1))
      else wait "$p" 2>/dev/null; BDONE=$((BDONE+1)); fi
    done
    pids="$alive"
  }
  fetch_blocks(){  # <base_url> <block-list-file>; appends the names it downloaded to $TMP/fetched.txt
    local base="$1" list="$2" b out total
    total=$(grep -c . "$list" | tr -d ' '); [ "$total" -ge 1 ] 2>/dev/null || total=1
    BDONE=0; RUNNING=0; pids=""; : > "$TMP/fetched.txt"
    while IFS= read -r b; do
      [ -n "$b" ] || continue
      out="$CACHE/$b"
      if block_valid "$out" "$b"; then BDONE=$((BDONE+1)); prog $((BDONE*100/total)) "$BDONE / $total files"; continue; fi
      rm -f "$out"                             # drop any truncated/corrupt partial
      echo "$b" >> "$TMP/fetched.txt"
      # download to <block>.dl and rename only on success: a killed run must not leave a
      # partial block under its real name (.part-* blocks are accepted if merely non-empty)
      ( dl -fL -C - -o "$out.dl" "$base/$STORE_TAG/$b" >/dev/null 2>&1 && mv -f "$out.dl" "$out" ) &
      pids="$pids $!"; RUNNING=$((RUNNING+1))
      if [ -e "$UT_STALLF" ]; then rm -f "$UT_STALLF"; [ "$PAR" -gt 1 ] && PAR=$(( (PAR + 1) / 2 )); detail "slow/stalled connection - downloading $PAR at a time"; fi
      while [ "$RUNNING" -ge "$PAR" ]; do sleep 0.2; reap_blocks; done
      prog $((BDONE*100/total)) "$BDONE / $total files"
    done < "$list"
    while [ "$RUNNING" -gt 0 ]; do sleep 0.2; reap_blocks; prog $((BDONE*100/total)) "$BDONE / $total files"; done
  }
  # verify only what fetch_blocks just downloaded (blocks it found already valid were hashed
  # there) -> names of bad/missing ones in $1
  check_fetched(){ : > "$1"; while IFS= read -r b; do block_valid "$CACHE/$b" "$b" || echo "$b" >> "$1"; done < "$TMP/fetched.txt"; }
  # First pass: the mirror if configured (self-host - ut4-install#23), else GitHub directly.
  FIRST_BASE="$DLBASE"; [ -n "$MIRROR_BASE" ] && FIRST_BASE="$MIRROR_BASE"
  [ -n "$MIRROR_BASE" ] && detail "trying self-hosted mirror first ($MIRROR_BASE) ..."
  fetch_blocks "$FIRST_BASE" "$TMP/blocks.txt"
  check_fetched "$TMP/bad.txt"
  # Second pass: re-fetch anything incomplete/corrupt/missing - always from GitHub. This is both
  # the existing corrupt-download retry AND the mirror-miss fallback: a mirror that doesn't have
  # every block yet (lazy-seeded CDN, partial rsync, or unreachable) degrades to plain GitHub for
  # just the blocks it was missing, instead of failing the whole sync.
  if [ -s "$TMP/bad.txt" ]; then
    if [ "$FIRST_BASE" != "$DLBASE" ]; then detail "some blocks missing on the mirror - falling back to GitHub ..."
    else detail "re-fetching incomplete/corrupt blocks ..."; fi
    fetch_blocks "$DLBASE" "$TMP/bad.txt"
    check_fetched "$TMP/bad2.txt"
    if [ -s "$TMP/bad2.txt" ]; then
      while IFS= read -r b; do echo "X block bad/missing: $b"; done < "$TMP/bad2.txt"
      echo "X some blocks failed integrity - re-run to resume"; exit 1
    fi
  fi

  # 5) assemble each file from its blocks (in order), verify sha256, restore +x
  phase "Verifying files"
  AN=$NEED; AI=0
  while IFS="$TAB" read -r path sha blocks xbit; do
    [ -n "$path" ] || continue
    AI=$((AI+1)); prog $((AI*100/AN)) "$AI / $AN files"
    mkdir -p "$DEST/$(dirname "$path")"
    if [ -z "$blocks" ] || [ "$blocks" = "-" ]; then
      : > "$DEST/$path.uttmp"    # empty file: no blocks in the store, create it empty
    else
      set --; oldIFS="$IFS"; IFS=','; for b in $blocks; do set -- "$@" "$CACHE/$b"; done; IFS="$oldIFS"
      cat "$@" > "$DEST/$path.uttmp"
    fi
    got=$(sha256of "$DEST/$path.uttmp")
    if [ "$got" != "$sha" ]; then
      echo "X sha mismatch: $path"; rm -f "$DEST/$path.uttmp"
      # .part-* blocks can't be checked by name, so a bad one would be reused forever: drop
      # this file's blocks so the next run re-fetches them.
      oldIFS="$IFS"; IFS=','; for b in $blocks; do [ "$b" = "-" ] || rm -f "$CACHE/$b"; done; IFS="$oldIFS"
      exit 1
    fi
    mv -f "$DEST/$path.uttmp" "$DEST/$path"
    [ "$xbit" = 1 ] && chmod +x "$DEST/$path"   # store holds content only - restore exec bit
  done < "$TMP/need.tsv"
  detail "assembled + verified $NEED files"
fi

# 6) clean update: remove files in the old manifest but not the new one
if [ -f "$LOCAL" ]; then
  awk -F"$TAB" '{print $1}' "$TMP/manifest.tsv" | sort > "$TMP/newpaths.txt"
  awk -F"$TAB" '{print $1}' "$LOCAL"            | sort > "$TMP/oldpaths.txt"
  comm -23 "$TMP/oldpaths.txt" "$TMP/newpaths.txt" | while IFS= read -r p; do
    [ -n "$p" ] && { rm -f "$DEST/$p"; detail "removed $p"; }
  done
fi

# 7) record installed manifest, drop the block cache
cp -f "$TMP/manifest.tsv" "$LOCAL"
rm -rf "$CACHE"
is_detail || printf '\r\033[K'
detail "SYNC-OK $BUILD_TAG -> $DEST ($NEED files updated)"
