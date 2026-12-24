#!/bin/bash
# ut-verify.sh - signed release-index verification (sourced by install.sh, install.command
# and sync-client.sh). bash 3.2 safe. See docs/SIGNING.md.
#
# Trust anchor: the installer writes its embedded allowed_signers to a file and exports its
# path as UT_ALLOWED_SIGNERS. This library never fetches a key.
# Mode: UT_REQUIRE_SIGNATURE=1 -> strict (a missing signature is fatal).
#       otherwise soft (a missing signature only warns). A signature that is PRESENT but bad
#       (invalid, expired, rolled back, wrong tag, hash mismatch) is fatal in both modes.
#
# ut_verify_index <tag> [state_dir]  ->  0 verified (UT_IDX = verified index path)
#                                        2 unsigned/unverifiable, tolerated in soft mode
#                                        1 failure (message already printed to stderr)
# ut_idx_sha <name> / ut_idx_size <name> / ut_idx_names  (read the verified index)

UT_SIG_PRINCIPAL="ut4-release"
UT_SIG_NAMESPACE="ut4-release"
UT_IDX=""
UT_IDX_SEQ=""
export UT_IDX_SEQ

_ut_err()  { printf 'X %s\n' "$*" >&2; }
_ut_warn() { printf '! %s\n' "$*" >&2; }
ut_strict() { [ "${UT_REQUIRE_SIGNATURE:-0}" = 1 ]; }

ut_sha256() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1
  elif command -v shasum >/dev/null 2>&1; then shasum -a 256 "$1" | awk '{print $1}'
  else openssl dgst -sha256 "$1" | awk '{print $NF}'; fi
}

# Can this machine verify OpenSSH signatures (ssh-keygen -Y verify needs OpenSSH >= 8.1)?
ut_can_verify() {
  command -v ssh-keygen >/dev/null 2>&1 || return 1
  local v
  v=$(ssh -V 2>&1 | sed -n 's/^OpenSSH_\([0-9]*\)\.\([0-9]*\).*/\1 \2/p' | head -1)
  if [ -n "$v" ]; then
    set -- $v
    [ "$1" -gt 8 ] || { [ "$1" -eq 8 ] && [ "$2" -ge 1 ]; } || return 1
  fi
  return 0
}

# _ut_unsigned <reason>: the "no usable signature" outcome. Soft: warn, 2. Strict: fail, 1.
_ut_unsigned() {
  if ut_strict; then _ut_err "$1 - refusing to continue (UT_REQUIRE_SIGNATURE=1)"; return 1; fi
  _ut_warn "$1 - continuing WITHOUT signature verification"; return 2
}

_ut_get() { curl -fsSL --connect-timeout 10 --max-time 120 -o "$2" "$1" 2>/dev/null && [ -s "$2" ]; }

ut_verify_index() {
  local tag="$1" state="${2:-}" work base got=0 now seq exp last itag
  UT_IDX=""
  work=$(mktemp -d "${TMPDIR:-/tmp}/utidx.XXXXXX") || { _ut_err "mktemp failed"; return 1; }
  # GitHub first (source of truth); the mirror is only a fallback for the index itself.
  for base in "${UT_RELEASE_BASE:-https://github.com/${UT_REPO:-ut4-hub/ut4-install}/releases/download}" ${UT_MIRROR_BASE:+"$UT_MIRROR_BASE"}; do
    rm -f "$work/release-index.json" "$work/release-index.json.sig"
    if _ut_get "$base/$tag/release-index.json" "$work/release-index.json" \
       && _ut_get "$base/$tag/release-index.json.sig" "$work/release-index.json.sig"; then got=1; break; fi
  done
  if [ "$got" != 1 ]; then rm -rf "$work"; _ut_unsigned "$tag has no signed release index"; return $?; fi
  if ! ut_can_verify; then rm -rf "$work"; _ut_unsigned "ssh-keygen (OpenSSH >= 8.1) not available to verify $tag"; return $?; fi
  if [ -z "${UT_ALLOWED_SIGNERS:-}" ] || [ ! -s "${UT_ALLOWED_SIGNERS:-/nonexistent}" ]; then
    rm -rf "$work"; _ut_unsigned "no trusted signing key available (UT_ALLOWED_SIGNERS)"; return $?; fi
  if [ "$(wc -c < "$work/release-index.json" | tr -d ' ')" -gt 1048576 ]; then
    rm -rf "$work"; _ut_err "release index for $tag is implausibly large"; return 1; fi

  if ! ssh-keygen -Y verify -f "$UT_ALLOWED_SIGNERS" -I "$UT_SIG_PRINCIPAL" -n "$UT_SIG_NAMESPACE" \
        -s "$work/release-index.json.sig" < "$work/release-index.json" >/dev/null 2>&1; then
    rm -rf "$work"; _ut_err "SIGNATURE INVALID for $tag release index - not published by us. Refusing to continue."; return 1
  fi

  itag=$(sed -n 's/^ *"tag": *"\([^"]*\)".*/\1/p' "$work/release-index.json" | head -1)
  seq=$(sed -n 's/^ *"sequence": *\([0-9][0-9]*\).*/\1/p' "$work/release-index.json" | head -1)
  exp=$(sed -n 's/^ *"expires_epoch": *\([0-9][0-9]*\).*/\1/p' "$work/release-index.json" | head -1)
  if [ "$itag" != "$tag" ]; then rm -rf "$work"; _ut_err "signed index is for '$itag', not '$tag' (replayed index?)"; return 1; fi
  if [ -z "$seq" ] || [ -z "$exp" ]; then rm -rf "$work"; _ut_err "signed index for $tag is malformed"; return 1; fi
  now="${UT_NOW:-$(date +%s)}"
  if [ "$now" -ge "$exp" ]; then rm -rf "$work"; _ut_err "signed index for $tag EXPIRED (expires_epoch=$exp) - refusing to continue"; return 1; fi
  if [ -n "$state" ]; then
    last=$(cat "$state/seq-$tag" 2>/dev/null || true); last="${last:-0}"
    case "$last" in *[!0-9]*) last=0 ;; esac
    if [ "$seq" -lt "$last" ]; then
      rm -rf "$work"; _ut_err "ROLLBACK: $tag index sequence $seq is lower than the last one seen ($last) - refusing to continue"; return 1; fi
    mkdir -p "$state" 2>/dev/null && printf '%s\n' "$seq" > "$state/seq-$tag" 2>/dev/null || _ut_warn "could not record sequence for anti-rollback"
  fi
  UT_IDX="$work/release-index.json"      # left in place for the caller's lifetime (mktemp dir)
  UT_IDX_SEQ="$seq"
  return 0
}

ut_idx_sha()   { sed -n 's/.*"name": *"'"$(printf '%s' "$1" | sed 's/[][\.*^$/]/\\&/g')"'", *"sha256": *"\([0-9a-f]*\)".*/\1/p' "$UT_IDX" | head -1; }
ut_idx_size()  { sed -n 's/.*"name": *"'"$(printf '%s' "$1" | sed 's/[][\.*^$/]/\\&/g')"'", *"sha256": *"[0-9a-f]*", *"size": *\([0-9]*\).*/\1/p' "$UT_IDX" | head -1; }
ut_idx_names() { sed -n 's/.*"name": *"\([^"]*\)", *"sha256".*/\1/p' "$UT_IDX"; }

# ut_check_file <path> <asset-name>: 0 matches the signed sha256, 1 mismatch / not listed.
ut_check_file() {
  local want got
  want=$(ut_idx_sha "$2")
  [ -n "$want" ] || { _ut_err "$2 is not listed in the signed release index"; return 1; }
  got=$(ut_sha256 "$1")
  [ "$got" = "$want" ] || { _ut_err "$2 does not match its signed sha256 (got $got, signed $want)"; return 1; }
  return 0
}

ut_idx_cleanup() { [ -n "$UT_IDX" ] && rm -rf "$(dirname "$UT_IDX")"; UT_IDX=""; return 0; }
