#!/usr/bin/env bash
# publish-map-pak.sh [--no-sign | --sign-only | --dry-run] [--no-archive] <linux|mac|win> [pak ...]
#
# Shared helper to push UE 5.9 map paks to release maps-<plat>-v2 as they are built, and keep that
# release's signed index (release-index.json + .sig = the checksum list the installers verify) current.
# Used by every agent that produces map paks (stock maps, converted community maps).
#
#   publish-map-pak.sh linux /mnt/nvme/ut4/maps59-Linux/DM-Chill-LinuxNoEditor.pak ...   upload, then sign
#   publish-map-pak.sh --no-sign win a.pak b.pak     upload only (batch several groups, then:)
#   publish-map-pak.sh --sign-only win               just (re)sign the release
#   publish-map-pak.sh --dry-run mac *.pak           validate names, show what would happen
#
# * Archive: after a successful upload each pak is also copied to the local master archive (a host of the maintainers' LAN:
#   $UT_MAP_ARCHIVE = user@host-a:/path/to/maps59, one dir per OS: linux/ win/ mac/) and that dir's
#   SHA256SUMS is updated. Only run this helper on paks that passed their checks. An archive failure is a loud
#   warning (exit 3 at the end) but never undoes the upload; --no-archive skips it; UT_MAP_ARCHIVE="" disables it.
# * Only maps-<plat>-v2 is ever touched (v1 = 5.8 is never written). The release is created as a
#   prerelease if missing. Paks already on the release with the same sha256 are skipped; a changed pak is
#   replaced with --clobber (the old index is removed first so installers never see "signed but wrong").
# * Pak names: must contain a dash; <Map>-<Plat>NoEditor.pak like v1 (LinuxNoEditor / WindowsNoEditor /
#   MacNoEditor); only [A-Za-z0-9._+-]. Patch paks end _P.pak.
# * Signing is serialised: a local lock (mkdir) stops two runs on one host, and after signing the helper
#   re-reads the release and re-signs if an upload from another host/agent landed in between (so the final index
#   always lists every asset). Key: UT_SIGN_KEY_FILE / UT4_RELEASE_SIGNING_KEY / ~/.config/ut4-release-signing.
# Settings that are not in git: the archive target comes from $UT_MAP_ARCHIVE or from the git-ignored local/ut4-local.env (template: local/ut4-local.env.example;
#   or UT_LOCAL_ENV=<file>).  Neither set and archiving wanted: the helper stops (exit 78) and says so; --no-archive / UT_MAP_ARCHIVE="" skip it on purpose.
# Needs: gh (logged in, write access to ut4-hub/ut4-install), jq, ssh-keygen, sha256sum or shasum.
set -euo pipefail
MODE=run
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
UT_LOCAL_ENV="${UT_LOCAL_ENV:-$HERE/../local/ut4-local.env}"
if [ -z "${UT_MAP_ARCHIVE+x}" ] && [ -f "$UT_LOCAL_ENV" ]; then set -a; . "$UT_LOCAL_ENV"; set +a; fi   # real settings (not in git)
ARCHIVE="${UT_MAP_ARCHIVE-__UNSET__}"
while [ $# -gt 0 ]; do case "$1" in
  --no-archive) ARCHIVE=""; shift ;;
  --no-sign) MODE=nosign; shift ;; --sign-only) MODE=signonly; shift ;; --dry-run) MODE=dry; shift ;; *) break ;; esac; done
if [ "$ARCHIVE" = "__UNSET__" ]; then
  if [ "$MODE" = run ]; then echo "X no archive target: set UT_MAP_ARCHIVE=user@host:/dir or create $UT_LOCAL_ENV (template: local/ut4-local.env.example); --no-archive or UT_MAP_ARCHIVE=\"\" skips the archive" >&2; exit 78; fi
  ARCHIVE=""
fi
PLAT="${1:?usage: publish-map-pak.sh [--no-sign|--sign-only|--dry-run] <linux|mac|win> [pak ...]}"; shift
case "$PLAT" in linux|mac|win) ;; win64) PLAT=win ;; *) echo "X bad platform '$PLAT'" >&2; exit 1 ;; esac
REPO="${UT_REPO:-ut4-hub/ut4-install}"; TAG="maps-$PLAT-v2"
sha256of() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | awk '{print $1}'; fi; }
say() { echo "[map-pak $PLAT] $*"; }
LOCK="${TMPDIR:-/tmp}/ut4-maps-$PLAT-v2.lock"
lock()   { local n=0; until mkdir "$LOCK" 2>/dev/null; do n=$((n+1)); [ $n -gt 120 ] && { echo "X lock $LOCK held too long (stale? rmdir it)" >&2; exit 1; }; sleep 5; done; trap 'rmdir "$LOCK" 2>/dev/null || true' EXIT; }

validate() {
  local f n bad=0
  for f in "$@"; do
    n=$(basename "$f")
    [ -f "$f" ] || { echo "X no such file: $f" >&2; bad=1; continue; }
    case "$n" in *.pak) ;; *) echo "X not a .pak: $n" >&2; bad=1 ;; esac
    case "$n" in *-*) ;; *) echo "X pak name has no dash (UE will not mount it): $n" >&2; bad=1 ;; esac
    case "$n" in *[!A-Za-z0-9._+-]*) echo "X unsafe character in pak name: $n" >&2; bad=1 ;; esac
    sz=$(wc -c < "$f" | tr -d ' '); { [ "$sz" -gt 0 ] && [ "$sz" -lt 2000000000 ]; } || { echo "X $n: size $sz (must be 1 B .. <2 GB)" >&2; bad=1; }
  done
  [ "$bad" = 0 ]
}

sign_now() {
  local try missing
  for try in 1 2 3 4; do
    bash "$HERE/sign-release.sh" "$PLAT" maps59
    # every asset must be listed in the index we just uploaded (another agent may have uploaded meanwhile)
    gh release download "$TAG" -R "$REPO" -p release-index.json -O - --clobber 2>/dev/null > "${TMPDIR:-/tmp}/idx.$$" || true
    missing=$(gh release view "$TAG" -R "$REPO" --json assets -q '.assets[].name' | grep -vE '^release-index\.json(\.sig)?$' | while read -r a; do grep -qF "\"$a\"" "${TMPDIR:-/tmp}/idx.$$" || echo "$a"; done)
    rm -f "${TMPDIR:-/tmp}/idx.$$"
    [ -z "$missing" ] && { say "index current ($TAG)"; return 0; }
    say "assets landed during signing, re-signing: $(echo $missing | tr '\n' ' ')"
  done
  echo "X index still stale after retries" >&2; return 1
}

if [ "$MODE" = signonly ]; then lock; sign_now; exit $?; fi
[ $# -gt 0 ] || { echo "X no pak files given" >&2; exit 1; }
validate "$@"
if [ "$MODE" = dry ]; then for f in "$@"; do say "would upload $(basename "$f") ($(wc -c < "$f" | tr -d ' ') bytes)"; done; say "dry run: nothing uploaded"; exit 0; fi

lock
# Create the release only when GitHub says it does not exist: a transient API error on "view" must not
# turn into a create attempt (which fails with "tag_name already exists" and aborts the upload).
rel_exists() { local i out; for i in 1 2 3 4; do
    if out=$(gh release view "$TAG" -R "$REPO" --json tagName -q .tagName 2>&1); then return 0; fi
    case "$out" in *"release not found"*|*"Not Found"*) return 1;; esac; sleep $((i*3)); done; return 2; }
rel_exists; rc=$?
if [ $rc -eq 1 ]; then
  gh release create "$TAG" -R "$REPO" --prerelease --latest=false \
    --title "UT4 Maps ($PLAT) v2 (UE 5.9)" --notes "UE 5.9 maps (network version 59000000). Not compatible with 5.8 clients." >/dev/null
elif [ $rc -eq 2 ]; then say "ERROR: cannot reach release $TAG (GitHub API); not uploading"; exit 1; fi
have=$(gh release view "$TAG" -R "$REPO" --json assets -q '.assets[]|"\(.name) \(.digest // "")"')
uploaded=0
for f in "$@"; do
  n=$(basename "$f"); sha=$(sha256of "$f")
  if printf '%s\n' "$have" | grep -qxF "$n sha256:$sha"; then say "have $n (identical)"; continue; fi
  if printf '%s\n' "$have" | grep -q "^$n "; then   # replacing: drop the index first, it would pin the old hash
    gh release delete-asset "$TAG" release-index.json -R "$REPO" --yes >/dev/null 2>&1 || true
    gh release delete-asset "$TAG" release-index.json.sig -R "$REPO" --yes >/dev/null 2>&1 || true
  fi
  say "upload $n"; gh release upload "$TAG" "$f" -R "$REPO" --clobber >/dev/null; uploaded=$((uploaded+1))
done
say "$uploaded pak(s) uploaded"
# local master copy (also for paks that were already identical on GitHub, so the archive converges)
arc_rc=0
if [ -n "$ARCHIVE" ]; then
  ahost="${ARCHIVE%%:*}"; apath="${ARCHIVE#*:}/$PLAT"
  if ssh -o BatchMode=yes -o ConnectTimeout=15 "$ahost" "mkdir -p '$apath'" 2>/dev/null; then
    for f in "$@"; do
      n=$(basename "$f"); sha=$(sha256of "$f")
      if rsync -t -e "ssh -o BatchMode=yes" "$f" "$ahost:$apath/$n.part" >/dev/null 2>&1 \
         && ssh -o BatchMode=yes "$ahost" "cd '$apath' && [ \"\$(sha256sum '$n.part' | cut -d' ' -f1)\" = '$sha' ] && mv -f '$n.part' '$n' \
              && { grep -v '  $n\$' SHA256SUMS 2>/dev/null; echo '$sha  $n'; } | LC_ALL=C sort -k2 > SHA256SUMS.new && mv -f SHA256SUMS.new SHA256SUMS"; then
        say "archived $n -> $ARCHIVE/$PLAT"
      else say "WARNING: archive of $n FAILED (upload is fine)"; arc_rc=3; ssh -o BatchMode=yes "$ahost" "rm -f '$apath/$n.part'" 2>/dev/null || true; fi
    done
  else say "WARNING: cannot reach archive $ARCHIVE (upload is fine)"; arc_rc=3; fi
fi
if [ "$MODE" = nosign ]; then say "not signed (--no-sign): run '$0 --sign-only $PLAT' after the batch"; exit $arc_rc; fi
sign_now || exit 1
exit $arc_rc
