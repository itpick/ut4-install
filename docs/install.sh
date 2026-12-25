#!/usr/bin/env bash
#
# UT4 on Unreal Engine 5.8 - Linux installer
#
# Works either way:
#   curl -fsSL https://ut4-hub.github.io/ut4-install/install.sh | bash
#   bash install.sh                       # after downloading it
#
# Downloads the Linux client (single tarball or split <2 GB parts), the full
# map-pak set, verifies, extracts, and prints how to run it. Safe to re-run.
#
# Flags:  --no-maps      skip the ~40 downloadable map paks
#         --dir <path>   install location (default: ~/UnrealTournament58)
#
set -euo pipefail

# -- config -----------------------------------------------------------------
# TODO(url): point DOWNLOAD_BASE at the GitHub Release that hosts the CLIENT.
# Once the Linux client is split + uploaded, this should be the release asset
# base, e.g.  https://github.com/ut4-hub/ut4-install/releases/download/client-linux-5.8
# Expected asset names:
#     ut4-client-linux.tar.zst              (single file, if not split)
#     ut4-client-linux.tar.zst.part-aa      ut4-client-linux.tar.zst.part-ab  ...
# If DOWNLOAD_BASE is set in the environment it forces a specific release; otherwise
# the installer lists the available client builds and lets you pick (default = latest).
DOWNLOAD_BASE="${DOWNLOAD_BASE:-}"
CLIENT_PREFIX="client-linux-"     # release tags for Linux client builds
ARCHIVE="ut4-client-linux.tar.zst"
MAPS_TAG="maps-linux-v1"          # map paks are shared across channels
REPO="ut4-hub/ut4-install"
# Optional self-hosted mirror (CDN/origin), tried before GitHub - GitHub remains the
# backup / source of truth (#23). Off by default: empty = zero behavior change. Its
# layout must mirror GitHub Releases exactly: $UT_MIRROR_BASE/<tag>/<asset>, e.g. a
# rsync/rclone mirror of https://github.com/ut4-hub/ut4-install/releases/download/.
MIRROR_BASE="${UT_MIRROR_BASE:-}"
INSTALL_DIR="${INSTALL_DIR:-}"      # default is per game line, set after the args: ~/UnrealTournament58 or ~/UnrealTournament59
RUN_DIR="LinuxNoEditor"          # 5.9 stages as Linux/ (set below with the line)
RUN_CMD="./UnrealTournament.sh"
WANT_MAPS=1
# -- game line (docs/RELEASE-5.9.md) ----------------------------------------
# "5.8" = the live UE 5.8 game. "5.9" = the UE 5.9 game: a FRESH install in its own folder with its
# own tags/maps, and it cannot play with 5.8 (different network version).
# >>> THE FLIP: change DEFAULT_LINE to "5.9" to make 5.9 what the installer gives people by default. <<<
DEFAULT_LINE="5.9"
LINE="${UT_LINE:-$DEFAULT_LINE}"
ALLOW_LINE_CHANGE=0               # --allow-line-change: let a run switch an existing install dir between lines
# Release channel: "stable" (default, pinned + tested) or "nightly" (latest dev build).
# The client tag is client-linux-<channel>; the shared block store is client-linux-store.
CHANNEL="${UT_CHANNEL:-stable}"
# -- release signing (docs/SIGNING.md) -------------------------------------
# Every release publishes release-index.json + .sig (OpenSSH Ed25519, namespace ut4-release).
# This is the trust anchor: the public key(s) allowed to sign releases. Rotation = add a line.
# SOFT mode (default): a release with no signature only warns. A signature that is present but
# bad (invalid / expired / rolled back / wrong tag / hash mismatch) is ALWAYS fatal.
# STRICT: UT_REQUIRE_SIGNATURE=1, or flip REQUIRE_SIG_DEFAULT to 1 once every channel is signed.
REQUIRE_SIG_DEFAULT=0
ALLOWED_SIGNERS='ut4-release namespaces="ut4-release" ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIPYzGCetcM85V9zB7+EjX1muHBKhvcCDKjs92uLB/gz7 ut4-release-2026'
# Where helper scripts / the GitHub API come from (override = test hooks; file:// works).
RAW_BASE="${UT_RAW_BASE:-https://raw.githubusercontent.com/$REPO/main}"
API_BASE="${UT_API_BASE:-https://api.github.com/repos/$REPO}"
# ----------------------------------------------------------------------------

# -- args (optional - pipe-safe: pass via `bash -s -- --no-maps`) ------------
while [ $# -gt 0 ]; do
  case "$1" in
    --no-maps) WANT_MAPS=0 ;;
    --nightly) CHANNEL="nightly" ;;
    --stable)  CHANNEL="stable" ;;
    --channel) shift; CHANNEL="${1:?--channel needs a name}" ;;
    --details|--verbose) UT_DETAILS=1 ;;
    --dir) shift; INSTALL_DIR="${1:?--dir needs a path}" ;;
    --line) shift; LINE="${1:?--line needs 5.8 or 5.9}" ;;
    --5.9|--59) LINE="5.9" ;;
    --5.8|--58) LINE="5.8" ;;
    --allow-line-change) ALLOW_LINE_CHANGE=1 ;;
    -h|--help) echo "usage: install.sh [--no-maps] [--nightly|--stable|--channel <name>] [--line 5.8|5.9] [--details] [--dir <path>]"; echo "  env: UT_MIN_SPEED=<bytes/s> abort+retry downloads slower than this for 45 s (default 65536; 0 = off), UT_LINE=5.8|5.9"; exit 0 ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
  shift
done

case "$LINE" in
  5.8|58) LINE="5.8"; TAGINFIX="" ;;
  5.9|59) LINE="5.9"; TAGINFIX="59-"; MAPS_TAG="${MAPS_TAG%-v1}-v2" ;;   # 5.9: client-<plat>-59-<channel>, maps-<plat>-v2
  *) echo "unknown game line '$LINE' (use 5.8 or 5.9)" >&2; exit 2 ;;
esac
[ "$LINE" = 5.9 ] && RUN_DIR="Linux"
INSTALL_DIR_EXPLICIT=1
if [ -z "$INSTALL_DIR" ]; then INSTALL_DIR_EXPLICIT=0; INSTALL_DIR="$HOME/UnrealTournament${LINE//./}"; fi
BLUE=$'\033[1;34m'; GREEN=$'\033[1;32m'; YELLOW=$'\033[1;33m'; RED=$'\033[1;31m'; DIM=$'\033[2m'; NC=$'\033[0m'
say()  { printf '%s==>%s %s\n'  "$BLUE"  "$NC" "$*"; }
ok()   { printf '%sOK%s %s\n'    "$GREEN" "$NC" "$*"; }
warn() { printf '%s!%s %s\n'    "$YELLOW" "$NC" "$*"; }
die()  { stop_key_watcher 2>/dev/null; is_detail || printf '\n'; printf '%sX %s%s\n'    "$RED" "$*" "$NC" >&2; exit 1; }

# ---- progress UI: a phase title + an updating bar by default; the verbose per-step log
# is hidden unless --details/UT_DETAILS=1 or you press 'd' during a download. A background
# key-watcher flips a shared state file, so the 'd' toggle is live AND sticky across this
# script and the sync helper (which reads the same $UT_STATEF). ----
mkdir -p "$INSTALL_DIR" 2>/dev/null || true
# Absolute path: we cd into INSTALL_DIR below, after which a relative --dir/INSTALL_DIR would
# resolve again from inside itself (sync helper, .download and extraction landed in dir/dir).
INSTALL_DIR="$(CDPATH='' cd -- "$INSTALL_DIR" 2>/dev/null && pwd || printf '%s' "$INSTALL_DIR")"
UT_STATEF="${UT_STATEF:-$INSTALL_DIR/.ut-details}"
printf '%s' "${UT_DETAILS:-0}" > "$UT_STATEF" 2>/dev/null || true
export UT_STATEF
UT_PHASE=""; UT_WATCHER=""; _BARW=30
is_detail(){ [ "$(cat "$UT_STATEF" 2>/dev/null)" = 1 ]; }
_fsize(){ stat -f%z "$1" 2>/dev/null || stat -c%s "$1" 2>/dev/null || echo 0; }
_gb(){ awk -v b="${1:-0}" 'BEGIN{printf "%.1f", b/1073741824}'; }
phase(){ UT_PHASE="$1"
  if is_detail; then printf '\n%s==>%s %s\n' "$BLUE" "$NC" "$1"
  else printf '\n%s%s%s  %spress d for details%s\n' "$BLUE" "$1" "$NC" "$DIM" "$NC"; fi; }
prog(){ # <pct> <status>
  is_detail && return 0
  local pct="${1:-0}" f i bar=""
  [ "$pct" -lt 0 ] 2>/dev/null && pct=0; [ "$pct" -gt 100 ] 2>/dev/null && pct=100
  f=$(( pct * _BARW / 100 ))
  for ((i=0;i<_BARW;i++)); do if [ "$i" -lt "$f" ]; then bar="${bar}#"; else bar="${bar}."; fi; done
  printf '\r  %s[%s]%s %3d%%  %s\033[K' "$GREEN" "$bar" "$NC" "$pct" "${2:-}"; }
detail(){ is_detail && printf '%s[%s] %s%s\n' "$DIM" "$(date +%T)" "$*" "$NC"; return 0; }
end_phase(){ is_detail || printf '\r\033[K'; }
# background key-watcher: 'd' flips the state file. Blocking single-char read (-n1) works on
# bash 3.2 (macOS). Only run it around downloads so it never races the y/N prompts.
start_key_watcher(){ { : </dev/tty; } 2>/dev/null || return 0; [ -n "$UT_WATCHER" ] && return 0
  ( while IFS= read -rsn1 _k </dev/tty 2>/dev/null; do
      case "$_k" in
        d|D) if [ "$(cat "$UT_STATEF" 2>/dev/null)" = 1 ]; then printf '0' > "$UT_STATEF"; printf '\n  %s-- details off --%s\n' "$DIM" "$NC"
             else printf '1' > "$UT_STATEF"; printf '\n  %s-- details on (press d to hide) --%s\n' "$DIM" "$NC"; fi ;;
      esac
    done ) & UT_WATCHER=$!; }
# '|| true': with no controlling terminal the watcher has already exited, kill fails, and as
# the last command of an && list that tripped set -e and silently ended the installer.
stop_key_watcher(){ [ -n "$UT_WATCHER" ] && kill "$UT_WATCHER" 2>/dev/null || true; UT_WATCHER=""; }
trap 'stop_key_watcher' EXIT

# Pipe-safe prompt: read from the controlling terminal, not stdin (which is the
# script itself when piped from curl). Falls back to the default with no TTY.
ask()  { local p="$1" d="$2" a=""; if { : </dev/tty; } 2>/dev/null; then printf '%s' "$p" >/dev/tty; IFS= read -r a </dev/tty || a=""; fi; printf '%s' "${a:-$d}"; }
md5of(){ if command -v md5sum >/dev/null; then md5sum "$1" | awk '{print $1}'; else md5 -q "$1"; fi; }

# Arrow-key selector over /dev/tty. Up/Down to move, Enter to choose. Echoes the
# selected item; falls back to the first item when there's no controlling terminal.
menu_pick() {
  local opts=("$@") n=$# sel=0 k rest i
  { : </dev/tty; } 2>/dev/null || { printf '%s' "${opts[0]}"; return; }
  printf '\033[?25l' >/dev/tty
  for ((i=0;i<n;i++)); do
    if [ "$i" -eq "$sel" ]; then printf '  \033[1;36m> %s\033[0m\n' "${opts[$i]}" >/dev/tty
    else printf '    %s\n' "${opts[$i]}" >/dev/tty; fi
  done
  while IFS= read -rsn1 k </dev/tty; do
    [ -z "$k" ] && break
    if [ "$k" = $'\033' ]; then IFS= read -rsn2 -t 0.2 rest </dev/tty || rest=""
      case "$rest" in '[A') sel=$(((sel-1+n)%n));; '[B') sel=$(((sel+1)%n));; esac; fi
    printf '\033[%dA' "$n" >/dev/tty
    for ((i=0;i<n;i++)); do
      if [ "$i" -eq "$sel" ]; then printf '\033[2K  \033[1;36m> %s\033[0m\n' "${opts[$i]}" >/dev/tty
      else printf '\033[2K    %s\n' "${opts[$i]}" >/dev/tty; fi
    done
  done
  printf '\033[?25h' >/dev/tty
  printf '%s' "${opts[$sel]}"
}

# Resolve DOWNLOAD_BASE: explicit env override wins; otherwise pin to the selected
# channel tag (client-linux-stable by default, client-linux-nightly with --nightly).
resolve_download_base() {
  [ -n "$DOWNLOAD_BASE" ] && { echo "$DOWNLOAD_BASE"; return; }
  echo "${UT_RELEASE_BASE:-https://github.com/$REPO/releases/download}/${CLIENT_PREFIX}${TAGINFIX}${CHANNEL}"
}

# Guard against a macOS user piping the Linux script by mistake.
if [ "$(uname -s)" = "Darwin" ]; then
  die "This is the Linux installer. On macOS use:
    curl -fsSL https://ut4-hub.github.io/ut4-install/install.command | bash"
fi

command -v curl >/dev/null || die "curl is required but not found. Install it and re-run."
command -v tar  >/dev/null || die "tar is required but not found."
if ! tar --help 2>/dev/null | grep -q -- '-I' && ! command -v zstd >/dev/null; then
  die "Need GNU tar (for 'tar -I zstd') or the 'zstd' tool. Install zstd and re-run."
fi

DOWNLOAD_BASE="$(resolve_download_base)"
[ -n "$DOWNLOAD_BASE" ] || DOWNLOAD_BASE="${UT_RELEASE_BASE:-https://github.com/$REPO/releases/download}/${CLIENT_PREFIX}${TAGINFIX}stable"

# Content-addressed store wiring (incremental updates). PLAT comes from the client
# prefix; BUILD_TAG is the resolved release tag. When the build publishes a
# manifest.json we sync only changed files from client-<plat>-store; otherwise we
# fall back to the full tarball below.
BUILD_TAG="${DOWNLOAD_BASE##*/}"
PLAT="${CLIENT_PREFIX#client-}"; PLAT="${PLAT%-}"

echo
say "UT4 on Unreal Engine ${LINE} - Linux installer"
echo "${DIM}    Game:        UE ${LINE}${NC}"
echo "${DIM}    Install dir: ${INSTALL_DIR}${NC}"
echo "${DIM}    Channel:     ${CHANNEL}$([ "$CHANNEL" = nightly ] && echo "  (latest dev build - may be unstable)")${NC}"
echo "${DIM}    Client src:  ${DOWNLOAD_BASE}${NC}"
echo "${DIM}    Maps:        $([ "$WANT_MAPS" = 1 ] && echo "full set ($MAPS_TAG)" || echo "skipped (--no-maps)")${NC}"
echo "${DIM}    $(is_detail && echo "Showing detailed log (press d to hide)." || echo "Tip: press d during download to show/hide the detailed log.")${NC}"
echo

mkdir -p "$INSTALL_DIR"; cd "$INSTALL_DIR"

# ---- game line: notice + guard. An install dir belongs to ONE line. 5.9 is a fresh install that
# cannot play with 5.8, so never let a 5.9 run overwrite a 5.8 install (or the reverse) by accident.
# .ut-line is written by this installer; a dir without it that holds a 5.8 install is "5.8" (legacy).
HAVE_LINE=""
if [ -f .ut-line ]; then HAVE_LINE="$(tr -d ' \r\n' < .ut-line)"
elif [ -e .installed-manifest.tsv ] || [ -e "$INSTALL_DIR/LinuxNoEditor" ]; then HAVE_LINE="5.8"; fi
if [ -n "$HAVE_LINE" ] && [ "$HAVE_LINE" != "$LINE" ]; then
  if [ "$ALLOW_LINE_CHANGE" = 1 ]; then
    warn "$INSTALL_DIR holds a UE $HAVE_LINE install; --allow-line-change given, so it will be REPLACED by UE $LINE (back up your settings first)."
  else
    die "$INSTALL_DIR already holds a UE $HAVE_LINE install, and this run would install UE $LINE there.
    UE 5.9 is a fresh install: it uses its own folder (default ~/UnrealTournament59) and does not touch 5.8.
    Re-run without --dir to use the default folder, pick another --dir, or pass --allow-line-change to replace it."
  fi
fi
printf '%s\n' "$LINE" > "$INSTALL_DIR/.ut-line"
if [ "$LINE" = 5.9 ]; then
  echo
  warn "UE 5.9 is a NEW major version of the game, installed fresh into $INSTALL_DIR."
  warn "  - 5.9 and 5.8 cannot play together: 5.9 clients only see 5.9 servers, and 5.8 clients only see 5.8 servers."
  warn "  - An existing UE 5.8 install is left exactly as it is (it is not updated or removed)."
  [ "$INSTALL_DIR_EXPLICIT" = 0 ] && [ -d "$HOME/UnrealTournament58" ] && warn "  - Found your 5.8 install at $HOME/UnrealTournament58: untouched. To update it instead, run with --line 5.8."
  echo
fi

# ---- signature verification setup: write the trust anchor, load the verify library ----
SIG_LIB=0; SIGNED=0
export UT_REQUIRE_SIGNATURE="${UT_REQUIRE_SIGNATURE:-$REQUIRE_SIG_DEFAULT}"
export UT_ALLOWED_SIGNERS="$INSTALL_DIR/.ut-allowed-signers"
printf '%s\n' "$ALLOWED_SIGNERS" > "$UT_ALLOWED_SIGNERS"
export UT_MIRROR_BASE="$MIRROR_BASE" UT_REPO="$REPO"
if curl -fsSL --connect-timeout 10 "$RAW_BASE/scripts/ut-verify.sh" -o "$INSTALL_DIR/.ut-verify.sh" 2>/dev/null && [ -s "$INSTALL_DIR/.ut-verify.sh" ]; then
  . "$INSTALL_DIR/.ut-verify.sh"; SIG_LIB=1
  if ut_strict; then detail "Signature verification: STRICT (UT_REQUIRE_SIGNATURE=1)"; fi
elif [ "$UT_REQUIRE_SIGNATURE" = 1 ]; then die "Could not load the signature verifier and UT_REQUIRE_SIGNATURE=1 - refusing to continue."
else warn "Could not load the signature verifier - continuing WITHOUT signature verification."; fi

UT_STALLF="${UT_STALLF:-$INSTALL_DIR/.ut-stall}"; rm -f "$UT_STALLF"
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

http_ok() { curl -fsSL -I -o /dev/null "$1" 2>/dev/null; }
fetch()   { say "Downloading $(basename "$2") ..."; dl -fL -C - -o "$2" "$1" || die "Download failed: $1"; }

# fetch_part <asset_name> <dest>  - try the mirror first (short timeout, no resume: a stale
# partial from a different origin must not be resumed into), fall back to GitHub on any miss.
# Existence discovery (which parts exist) stays on GitHub above; this only picks where the
# bytes come from once a part is known to exist.
fetch_part() {
  local asset="$1" dest="$2"
  if [ -n "$MIRROR_BASE" ]; then
    if curl -fL --retry 1 --connect-timeout 4 -o "$dest" "$MIRROR_BASE/$BUILD_TAG/$asset" >/dev/null 2>&1 && [ -s "$dest" ]; then
      return 0
    fi
    rm -f "$dest"
  fi
  dl -fL -C - -o "$dest" "$DOWNLOAD_BASE/$asset" >/dev/null 2>&1
}

install_client() {
  local sync_failed=0
  # Prefer incremental content-addressed sync when the build publishes a manifest.
  # It downloads only files whose hash changed vs the installed manifest; a fresh
  # install pulls everything, an update pulls just the delta. Falls back to the full
  # tarball if the manifest or the sync helper isn't reachable.
  if http_ok "$DOWNLOAD_BASE/manifest.tsv"; then
    detail "Incremental update available - syncing only changed files ..."
    local sc="$INSTALL_DIR/.sync-client.sh"
    if curl -fsSL "$RAW_BASE/scripts/sync-client.sh" -o "$sc" 2>/dev/null; then
      start_key_watcher   # sync helper drives its own progress phases; reads the same $UT_STATEF
      # A failed sync drops the damaged blocks it found and keeps the good ones, so a second pass only fetches what is
      # missing. 3 = signature failure: never retried.
      local src=0 try
      for try in 1 2; do
        src=0
        UT_PAR="${UT_PAR:-6}" UT_MIRROR_BASE="$MIRROR_BASE" bash "$sc" "$PLAT" "$BUILD_TAG" "$INSTALL_DIR" || src=$?
        case "$src" in 0|3) break ;; esac
        [ "$try" = 1 ] && warn "The download was incomplete or damaged - fetching the missing part again ..."
      done
      if [ "$src" = 0 ]; then
        stop_key_watcher; end_phase; rm -f "$sc"; ok "Client up to date (incremental)."; return 0
      fi
      stop_key_watcher; end_phase
      # 3 = the signed release index did not check out. Never fall back to the archive path for that.
      [ "$src" = 3 ] && die "Release signature/hash verification failed - not installing. See docs/SIGNING.md."
      sync_failed=1
      warn "Incremental sync failed - falling back to the full archive."
    else
      warn "Couldn't fetch the sync helper - falling back to the full archive."
    fi
    rm -f "$sc"
  fi

  # Files of an unfinished sync are not an install: only a folder whose last sync completed (it then has an
  # installed manifest) or a pre-manifest install may be kept as it is.
  if [ "$sync_failed" = 0 ] && [ -x "$INSTALL_DIR/$RUN_DIR/UnrealTournament.sh" ]; then
    ok "Client already present at $INSTALL_DIR/$RUN_DIR"
    case "$(ask "Re-download and reinstall the client? [y/N] " "n")" in
      [yY]*) rm -rf "$INSTALL_DIR/$RUN_DIR" ;;
      *) return 0 ;;
    esac
  fi

  # 'tar -I zstd' execs the zstd binary, so this path cannot extract without it. Check
  # before pulling ~9 GB of parts, not after (the incremental path above needs no zstd).
  command -v zstd >/dev/null || die "The full-archive install needs the 'zstd' tool (e.g. sudo apt install zstd). Install it and re-run."
  local work="$INSTALL_DIR/.download"; mkdir -p "$work"
  local final="$work/$ARCHIVE"
  local attempt parts rc=0
  if [ "$SIG_LIB" = 1 ]; then
    ut_verify_index "$BUILD_TAG" "$INSTALL_DIR/.ut-seq" || rc=$?
    [ "$rc" = 1 ] && die "Release signature verification failed - not installing. See docs/SIGNING.md."
    [ "$rc" = 0 ] && { SIGNED=1; detail "Release index signature OK (sequence $UT_IDX_SEQ)"; }
  fi
  for attempt in 1 2; do
    phase "Downloading UT4"; detail "Locating client parts ..."
    parts=(); local suffixes=() c1 c2 stop
    if http_ok "$DOWNLOAD_BASE/$ARCHIVE"; then
      suffixes=("")
    else
      for c1 in a b c d e f g h i j k l m n o p q r s t u v w x y z; do
        stop=0
        for c2 in a b c d e f g h i j k l m n o p q r s t u v w x y z; do
          if http_ok "$DOWNLOAD_BASE/$ARCHIVE.part-${c1}${c2}"; then suffixes+=("part-${c1}${c2}"); else stop=1; break; fi
        done
        [ "$stop" = 1 ] && break
      done
    fi
    [ ${#suffixes[@]} -gt 0 ] || die "No client found at $DOWNLOAD_BASE (checked single file and part-aa).
The client release may not be uploaded yet - see the README for the manual (oras) install."
    # total download size (sum of part Content-Lengths) so the bar can show GB progress.
    # Size is probed from GitHub (source of truth); the bytes themselves come from the
    # mirror-first fetch_part below when a mirror is configured.
    local total_bytes=0 cl s out asset url
    for s in "${suffixes[@]}"; do
      if [ -z "$s" ]; then url="$DOWNLOAD_BASE/$ARCHIVE"; else url="$DOWNLOAD_BASE/$ARCHIVE.$s"; fi
      cl=$(curl -fsSLI "$url" 2>/dev/null | awk 'tolower($1)=="content-length:"{v=$2} END{gsub(/\r/,"",v); print v+0}' || true)
      total_bytes=$(( total_bytes + ${cl:-0} ))
    done
    detail "Downloading ${#suffixes[@]} part(s) in parallel ...$([ -n "$MIRROR_BASE" ] && echo " (mirror first, GitHub backup)")"
    local dlpids=()
    for s in "${suffixes[@]}"; do
      if [ -z "$s" ]; then out="$work/$ARCHIVE"; asset="$ARCHIVE"
      else out="$work/$ARCHIVE.$s"; asset="$ARCHIVE.$s"; fi
      fetch_part "$asset" "$out" &
      dlpids+=("$!"); parts+=("$out")
    done
    start_key_watcher
    # live byte-level progress bar while the parallel curls run
    local alive have f pid
    while :; do
      alive=0; for pid in "${dlpids[@]}"; do kill -0 "$pid" 2>/dev/null && alive=1; done
      have=0; for f in "${parts[@]}"; do [ -f "$f" ] && have=$(( have + $(_fsize "$f") )); done
      if [ "$total_bytes" -gt 0 ]; then prog $(( have * 100 / total_bytes )) "$(_gb "$have") / $(_gb "$total_bytes") GB"
      else prog 50 "$(_gb "$have") GB"; fi
      [ "$alive" = 0 ] && break
      sleep 0.3
    done
    local dlfail=0
    for pid in "${dlpids[@]}"; do wait "$pid" || dlfail=1; done
    stop_key_watcher
    [ "$dlfail" = 0 ] || die "One or more parts failed to download - re-run to resume."
    prog 100 "download complete"; detail "Fetched ${#parts[@]} file(s)."

    phase "Verifying files"
    local sigbad=0 pp
    if [ "$SIGNED" = 1 ]; then
      detail "Checking parts against the signed index ..."
      local want_names got_names
      want_names=$(ut_idx_names | grep -F "$ARCHIVE" | sort || true)
      got_names=$(for pp in "${parts[@]}"; do basename "$pp"; done | sort)
      [ "$want_names" = "$got_names" ] || die "The client parts on the server do not match the signed index (expected: $(printf '%s' "$want_names" | tr '\n' ' ')). Re-run, or see docs/SIGNING.md."
      for pp in "${parts[@]}"; do ut_check_file "$pp" "$(basename "$pp")" || sigbad=1; done
    fi
    if [ ${#parts[@]} -gt 1 ]; then detail "Joining ${#parts[@]} parts ..."; cat "${parts[@]}" > "$final.joined"; mv "$final.joined" "$final"; fi
    prog 50 "checking archive integrity"
    if [ "$sigbad" = 0 ] && { ! command -v zstd >/dev/null || zstd -t "$final" >/dev/null 2>&1; }; then prog 100 "archive OK"; detail "Archive looks good."; break; fi

    if [ "$attempt" = 1 ]; then
      warn "Archive failed integrity check - purging cached parts and re-downloading fresh (from GitHub) ..."
      MIRROR_BASE=""   # a stale/bad mirror copy must not be fetched again
      rm -f "$work/$ARCHIVE" "$work/$ARCHIVE".part-* "$final.joined"
    else
      die "Archive still failed integrity check after a clean re-download.
Please try again later, or use the manual (oras) install in the README."
    fi
  done

  phase "Extracting"; prog 0 "unpacking ~16 GB (give it a minute)"
  if tar --help 2>/dev/null | grep -q -- '-I'; then tar -I zstd -xf "$final" -C "$INSTALL_DIR"
  else zstd -dc "$final" | tar -xf - -C "$INSTALL_DIR"; fi
  [ -x "$INSTALL_DIR/$RUN_DIR/UnrealTournament.sh" ] || die "Extraction finished but $RUN_DIR/UnrealTournament.sh is missing."
  chmod +x "$INSTALL_DIR/$RUN_DIR/UnrealTournament.sh" 2>/dev/null || true
  rm -rf "$work"
  end_phase; ok "Client installed."
}

install_maps() {
  [ "$WANT_MAPS" = 1 ] || { detail "Skipping map paks (--no-maps)."; return 0; }
  local pakdir; pakdir=$(find "$INSTALL_DIR" -type d -path '*/Content/Paks' 2>/dev/null | head -1 || true)
  [ -n "$pakdir" ] || { warn "Couldn't find the client's Content/Paks dir - skipping maps."; return 0; }

  phase "Downloading maps"; detail "Fetching the full map set ($MAPS_TAG) ..."
  local json; json=$(curl -fsSL "$API_BASE/releases/tags/$MAPS_TAG") \
    || { warn "Couldn't reach the maps release - skipping."; return 0; }

  # Optional checksum manifest (md5sum format), if the release ships one.
  local sums="" sums_url
  sums_url=$(printf '%s' "$json" | grep -oE '"browser_download_url": *"[^"]*(checksums|md5)[^"]*"' | sed -E 's/.*"(https[^"]+)".*/\1/' | head -1 || true)   # no sums asset -> grep exits 1; under pipefail + set -e that aborted the installer
  [ -n "$sums_url" ] && sums=$(curl -fsSL "$sums_url" 2>/dev/null || true)

  # "<size>\t<url>" per .pak. The asset's "size" precedes its browser_download_url in the API
  # JSON (pretty or minified), so tokenise both keys in order and pair them up. The size lets
  # us tell a complete pak from a partial one left by an interrupted run (the maps releases
  # ship no checksum file, so size is the only integrity signal we have).
  local urls; urls=$(printf '%s' "$json" | grep -oE '"(size|browser_download_url)": *("[^"]*"|[0-9]+)' \
    | awk '{ v=$0; sub(/^"[a-z_]+": */, "", v); gsub(/"/, "", v) }
           /^"size"/ { sz=v; next }
           v ~ /\.pak$/ { print sz "\t" v; sz="" }' || true)
  [ -n "$urls" ] || { warn "No .pak assets found in $MAPS_TAG - skipping."; return 0; }

  # Signed map index: only paks listed in it are installed, each checked against its signed sha256.
  local maps_signed=0 mrc=0
  if [ "$SIG_LIB" = 1 ]; then
    ut_verify_index "$MAPS_TAG" "$INSTALL_DIR/.ut-seq" || mrc=$?
    [ "$mrc" = 1 ] && die "Map release signature verification failed - not installing maps. See docs/SIGNING.md."
    [ "$mrc" = 0 ] && { maps_signed=1; detail "Maps index signature OK (sequence $UT_IDX_SEQ)"; }
  elif [ "$UT_REQUIRE_SIGNATURE" = 1 ]; then die "Cannot verify maps (verifier unavailable, UT_REQUIRE_SIGNATURE=1)."; fi
  local total par="${UT_MAP_PAR:-6}"; total=$(printf '%s\n' "$urls" | grep -c . || true)
  local mfails="$INSTALL_DIR/.map-failures" msigf="$INSTALL_DIR/.map-sigfail" munl="$INSTALL_DIR/.map-unsigned"; rm -f "$mfails" "$msigf" "$munl"
  detail "Downloading $total map pak(s) (parallel x$par) ..."
  # bounded-parallel: each worker fetches one pak to <name>.part, checks its size (and md5 if
  # the release ships sums), then renames it into place - so a killed run never leaves a
  # partial pak under the real name. md5of/_fsize + $sums/$pakdir/is_detail are inherited.
  start_key_watcher
  local mpids=() cnt=0 p launched=0 want u
  prog 0 "0 / $total maps"
  while IFS=$'\t' read -r want u; do
    [ -n "$u" ] || continue
    (
      m_name=$(basename "$u"); m_dest="$pakdir/$m_name"
      if [ "$maps_signed" = 1 ]; then
        [ -n "$(ut_idx_sha "$m_name")" ] || { echo "$m_name" >> "$munl"; exit 0; }
        want=$(ut_idx_size "$m_name")
      fi
      if [ -n "$want" ]; then [ "$(_fsize "$m_dest")" = "$want" ] && { detail "$m_name (have it)"; exit 0; }
      elif [ -s "$m_dest" ]; then detail "$m_name (have it)"; exit 0; fi
      rm -f "$m_dest.part"
      if ! dl -fL -C - -o "$m_dest.part" "$u" >/dev/null 2>&1 \
         || { [ "$maps_signed" != 1 ] && [ -n "$want" ] && [ "$(_fsize "$m_dest.part")" != "$want" ]; }; then   # signed: the sha256 check below covers size too
        detail "failed: $m_name (skipping)"; rm -f "$m_dest.part"; echo "$m_name" >> "$mfails"; exit 0; fi
      if [ "$maps_signed" = 1 ] && ! ut_check_file "$m_dest.part" "$m_name" >/dev/null 2>&1; then
        detail "signed sha256 mismatch: $m_name"; rm -f "$m_dest.part"; echo "$m_name" >> "$msigf"; exit 0; fi
      if [ -n "$sums" ]; then
        m_want=$(printf '%s\n' "$sums" | grep -F "$m_name" | awk '{print $1}' | head -1 || true)
        if [ -n "$m_want" ]; then m_got=$(md5of "$m_dest.part")
          [ "$m_want" = "$m_got" ] || { detail "md5 mismatch: $m_name (skipping)"; rm -f "$m_dest.part"; echo "$m_name" >> "$mfails"; exit 0; }
        fi
      fi
      mv -f "$m_dest.part" "$m_dest"
      detail "+ $m_name"
    ) &
    mpids+=("$!"); cnt=$((cnt+1)); launched=$((launched+1))
    if [ "$cnt" -ge "$par" ]; then for p in "${mpids[@]}"; do wait "$p"; done; mpids=(); cnt=0; if [ -e "$UT_STALLF" ]; then rm -f "$UT_STALLF"; [ "$par" -gt 1 ] && par=$(( (par + 1) / 2 )); detail "slow/stalled connection - downloading $par at a time"; fi; prog $((launched*100/total)) "$launched / $total maps"; fi
  done <<EOF
$urls
EOF
  for p in ${mpids[@]+"${mpids[@]}"}; do wait "$p"; done   # bash 3.2 + set -u: a bare "${a[@]}" on an empty array is "unbound"
  stop_key_watcher
  prog 100 "$total / $total maps"; end_phase
  if [ -s "$msigf" ]; then
    die "Map pak(s) failed the signed-hash check (not installed): $(tr '\n' ' ' < "$msigf"). See docs/SIGNING.md."
  fi
  if [ -s "$munl" ]; then warn "$(grep -c . "$munl" || true) map pak(s) on the server are not in the signed index and were skipped: $(tr '\n' ' ' < "$munl")"; rm -f "$munl"; fi
  if [ -s "$mfails" ]; then
    warn "$(grep -c . "$mfails" || true) map pak(s) failed to download - re-run to retry: $(tr '\n' ' ' < "$mfails")"
    rm -f "$mfails"
  fi
  ok "Map set installed to $pakdir"
}

# Optional login helper (docs/PLAY.md): a small `ut4-play` command that signs in to the master
# server (token kept in the OS keychain) and launches the game already authenticated. Best
# effort - a failure here never fails the install, and the normal launch above is unchanged.
install_play() {
  local base="${UT_PLAY_BASE:-https://ut4-hub.github.io/ut4-install}" f="$INSTALL_DIR/ut4-play"
  if curl -fsSL "$base/ut4-play" -o "$f.new" 2>/dev/null && head -c2 "$f.new" | grep -q '#!'; then
    mv -f "$f.new" "$f"; chmod +x "$f"
    local apps="${XDG_DATA_HOME:-$HOME/.local/share}/applications" dname="UT4 (signed in)" dfile="ut4-play.desktop"
    [ "$LINE" = 5.9 ] && { dname="UT4 5.9 (signed in)"; dfile="ut4-play-59.desktop"; }   # never overwrite the 5.8 entry
    if mkdir -p "$apps" 2>/dev/null; then
      printf '[Desktop Entry]\nType=Application\nName=%s\nComment=Log in to the UT4 master server and play\nExec="%s" --dir "%s"\nTerminal=true\nCategories=Game;\n' \
        "$dname" "$f" "$INSTALL_DIR" > "$apps/$dfile" 2>/dev/null || true
    fi
  else
    rm -f "$f.new"; warn "Couldn't fetch the optional ut4-play login helper - skipping (see docs/PLAY.md)."
  fi
}

install_client
install_maps
install_play
end_phase

echo
ok "Installed to $INSTALL_DIR/$RUN_DIR"
echo
say "To play:"
echo "    cd \"$INSTALL_DIR/$RUN_DIR\" && $RUN_CMD"
echo
[ -x "$INSTALL_DIR/ut4-play" ] && echo "    Signed in to the master server (login kept in your keychain):
    \"$INSTALL_DIR/ut4-play\"     ${DIM}(also in your app menu as \"UT4 (signed in)\")${NC}"
echo "${DIM}    Black screen or a hang on startup? Try:  $RUN_CMD -onethread${NC}"
echo "${DIM}    (some Mesa/RADV Vulkan combos deadlock without it)${NC}"
echo
