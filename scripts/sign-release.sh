#!/usr/bin/env bash
# sign-release.sh <plat> <channel>
#
# Build + sign + upload the signed release index for one release:
#   sign-release.sh linux stable   -> release client-linux-stable
#   sign-release.sh mac   nightly  -> release client-mac-nightly
#   sign-release.sh win64 store    -> release client-win64-store   (block store)
#   sign-release.sh win   maps     -> release maps-win-v1          (also: mac, linux; win64 == win)
#   sign-release.sh linux 5.8      -> release client-linux-5.8     (any other channel = build tag suffix)
# UE 5.9 line:
#   sign-release.sh linux 59-nightly -> client-linux-59-nightly    (also 59-stable)
#   sign-release.sh linux store-59   -> client-linux-store-59      (5.9 block store)
#   sign-release.sh win   maps59     -> maps-win-v2                (5.9 map paks; also mac, linux)
# Uploads release-index.json + release-index.json.sig to that release. Existing assets are never
# modified or deleted (only a previous release-index.json[.sig] is replaced).
#
# The index lists every asset (name, sha256, size) plus a monotonically increasing sequence
# number and an expiry. sha256s come from GitHub's asset digests (no multi-GB downloads); the
# small manifest files are downloaded and hashed locally and cross-checked against the digest.
#
# Key: $UT_SIGN_KEY_FILE, else $UT4_RELEASE_SIGNING_KEY (key CONTENT, as the Actions secret),
#      else ~/.config/ut4-release-signing/ut4_release_ed25519. Never printed.
# Env: UT_REPO (default ut4-hub/ut4-install)   UT_SIG_VALID_DAYS (default 90)
#      UT_SIGN_REFRESH_ONLY=1  re-sign only if the release already has an index (used by the
#                              scheduled refresh; a release a publisher has un-signed mid-update is skipped)
#      UT_SIGN_OUT=<dir>  write the index + sig there and do NOT upload (testing)
#      UT_SIGN_FROM_DIR=<dir>  testing: take the asset list from local files instead of gh
#                              (implies no upload; index lands in UT_SIGN_OUT, default that dir)
#      UT_SIGN_ALLOWED=<file>  allowed_signers used for the pre-upload self-check (default: repo file)
#      GH_TOKEN / UT_GH_TOKEN  token for gh (else gh's own login)
# Requires: gh, jq, curl-free; ssh-keygen (OpenSSH >= 8.1), sha256sum or shasum.
set -euo pipefail
PLAT="${1:?usage: sign-release.sh <linux|mac|win64|win> <stable|nightly|store|maps|<build>>}"
CHAN="${2:?channel}"
REPO="${UT_REPO:-ut4-hub/ut4-install}"
DAYS="${UT_SIG_VALID_DAYS:-90}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
[ -n "${UT_GH_TOKEN:-}" ] && [ -z "${GH_TOKEN:-}" ] && export GH_TOKEN="$UT_GH_TOKEN"
say() { echo "[sign $PLAT/$CHAN] $*" >&2; }
die() { echo "X sign-release: $*" >&2; exit 1; }

case "$PLAT" in
  linux|mac|win64|win) ;;
  *) die "unknown platform '$PLAT'" ;;
esac
if [ "$CHAN" = maps ] || [ "$CHAN" = maps59 ]; then
  P="$PLAT"; [ "$P" = win64 ] && P=win; V=v1; [ "$CHAN" = maps59 ] && V=v2; TAG="maps-$P-$V"; PLAT="$P"
else [ "$PLAT" = win ] && PLAT=win64; TAG="client-$PLAT-$CHAN"; fi
case "$CHAN" in *[!A-Za-z0-9._-]*) die "bad channel '$CHAN'" ;; esac

for c in jq ssh-keygen; do command -v "$c" >/dev/null || die "$c required"; done
[ -n "${UT_SIGN_FROM_DIR:-}" ] || command -v gh >/dev/null || die "gh required"
[ -z "${UT_SIGN_FROM_DIR:-}" ] || UT_SIGN_OUT="${UT_SIGN_OUT:-$UT_SIGN_FROM_DIR}"
sha256of() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | awk '{print $1}'; fi; }

TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT; chmod 700 "$TMP"
# --- key (file or content), kept 0600 in $TMP and removed on exit ---
KEY="$TMP/key"
if [ -n "${UT_SIGN_KEY_FILE:-}" ]; then cp "$UT_SIGN_KEY_FILE" "$KEY"
elif [ -n "${UT4_RELEASE_SIGNING_KEY:-}" ]; then printf '%s\n' "$UT4_RELEASE_SIGNING_KEY" > "$KEY"
elif [ -f "$HOME/.config/ut4-release-signing/ut4_release_ed25519" ]; then cp "$HOME/.config/ut4-release-signing/ut4_release_ed25519" "$KEY"
else die "no signing key (set UT4_RELEASE_SIGNING_KEY or UT_SIGN_KEY_FILE)"; fi
chmod 600 "$KEY"

if [ "${UT_SIGN_REFRESH_ONLY:-0}" = 1 ] && [ -z "${UT_SIGN_FROM_DIR:-}" ]; then
  gh release view "$TAG" -R "$REPO" --json assets -q '.assets[].name' 2>/dev/null | grep -qx release-index.json \
    || { say "no existing index on $TAG - skipping refresh"; exit 0; }
fi
say "reading assets of $TAG"
if [ -n "${UT_SIGN_FROM_DIR:-}" ]; then
  for f in "$UT_SIGN_FROM_DIR"/*; do
    b=$(basename "$f"); case "$b" in release-index.json|release-index.json.sig) continue ;; esac
    jq -cn --arg n "$b" --argjson z "$(wc -c < "$f" | tr -d ' ')" '{name:$n,size:$z,digest:null}'
  done | jq -s '{assets:.}' > "$TMP/assets.json"
else
  gh release view "$TAG" -R "$REPO" --json assets > "$TMP/assets.json" || die "release $TAG not found"
fi
jq -r '.assets[] | select(.name != "release-index.json" and .name != "release-index.json.sig") | [.name,(.size|tostring),(.digest // "")] | @tsv' \
  "$TMP/assets.json" | LC_ALL=C sort > "$TMP/assets.tsv"
[ -s "$TMP/assets.tsv" ] || die "$TAG has no assets to sign"

: > "$TMP/entries.txt"
n=0; total=$(wc -l < "$TMP/assets.tsv" | tr -d ' ')
while IFS=$'\t' read -r name size digest; do
  n=$((n+1))
  case "$name" in *[!A-Za-z0-9._+-]*|"") die "refusing asset with unsafe name: $name" ;; esac
  sha=""; want="${digest#sha256:}"; [ "$digest" = "$want" ] && want=""
  case "$name" in manifest.*) small=1 ;; *) small=0 ;; esac
  if [ "$small" = 1 ] || [ -z "$want" ]; then
    [ -n "$want" ] || say "no digest for $name ($size bytes) - downloading to hash it"
    mkdir -p "$TMP/dl"; rm -f "$TMP/dl/$name"
    if [ -n "${UT_SIGN_FROM_DIR:-}" ]; then sha=$(sha256of "$UT_SIGN_FROM_DIR/$name")
    else
      gh release download "$TAG" -R "$REPO" -p "$name" -D "$TMP/dl" --clobber >/dev/null 2>&1 || die "download of $name failed"
      sha=$(sha256of "$TMP/dl/$name"); rm -f "$TMP/dl/$name"
    fi
    [ -z "$want" ] || [ "$want" = "$sha" ] || die "$name: downloaded sha256 $sha != GitHub digest $want"
  else sha="$want"; fi
  case "$sha" in *[!0-9a-f]*|"") die "bad sha256 for $name" ;; esac
  [ "${#sha}" = 64 ] || die "bad sha256 length for $name"
  printf '%s\t%s\t%s\n' "$name" "$sha" "$size" >> "$TMP/entries.txt"
done < "$TMP/assets.tsv"
say "hashed $total assets"

# --- sequence: strictly above the previous index and at least the current epoch ---
NOW=$(date +%s); SEQ="$NOW"; PREV=0
if [ -z "${UT_SIGN_OUT:-}" ] && gh release download "$TAG" -R "$REPO" -p release-index.json -D "$TMP/prev" >/dev/null 2>&1; then
  PREV=$(sed -n 's/^ *"sequence": *\([0-9][0-9]*\).*/\1/p' "$TMP/prev/release-index.json" | head -1); PREV="${PREV:-0}"
fi
[ "$SEQ" -gt "$PREV" ] || SEQ=$((PREV+1))
EXP=$((NOW + DAYS*86400))
iso() { date -u -r "$1" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ; }

IDX="$TMP/release-index.json"
{
  printf '{\n  "schema": 1,\n  "tag": "%s",\n  "platform": "%s",\n  "channel": "%s",\n' "$TAG" "$PLAT" "$CHAN"
  printf '  "sequence": %s,\n  "issued": "%s",\n  "issued_epoch": %s,\n  "expires": "%s",\n  "expires_epoch": %s,\n' "$SEQ" "$(iso "$NOW")" "$NOW" "$(iso "$EXP")" "$EXP"
  printf '  "files": [\n'
  awk -F'\t' '{ printf "%s    {\"name\": \"%s\", \"sha256\": \"%s\", \"size\": %s}", (NR>1?",\n":""), $1, $2, $3 } END { printf "\n" }' "$TMP/entries.txt"
  printf '  ]\n}\n'
} > "$IDX"
jq -e . "$IDX" >/dev/null || die "generated index is not valid JSON"

ssh-keygen -Y sign -q -f "$KEY" -n ut4-release "$IDX" || die "signing failed"
[ -s "$IDX.sig" ] || die "no signature produced"
# self-check against the committed allowed_signers before anything is uploaded
ssh-keygen -Y verify -f "${UT_SIGN_ALLOWED:-$HERE/../allowed_signers}" -I ut4-release -n ut4-release -s "$IDX.sig" < "$IDX" >/dev/null 2>&1 \
  || die "signature does not verify against allowed_signers (wrong key?)"
say "signed $TAG: sequence $SEQ, expires $(iso "$EXP"), $total files"

if [ -n "${UT_SIGN_OUT:-}" ]; then
  mkdir -p "$UT_SIGN_OUT"; cp "$IDX" "$IDX.sig" "$UT_SIGN_OUT/"; say "wrote $UT_SIGN_OUT (not uploaded)"; exit 0
fi
# drop the old sig first so the window between the two uploads reads as "unsigned" (soft mode
# tolerates it) rather than "new index, old signature" (a hard verification failure).
gh release delete-asset "$TAG" release-index.json.sig -R "$REPO" --yes >/dev/null 2>&1 || true
gh release upload "$TAG" "$IDX" -R "$REPO" --clobber >/dev/null || die "upload of release-index.json failed"
gh release upload "$TAG" "$IDX.sig" -R "$REPO" --clobber >/dev/null || die "upload of release-index.json.sig failed"
say "SIGN-OK $TAG"
