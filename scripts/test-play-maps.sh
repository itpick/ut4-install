#!/usr/bin/env bash
# Test for the map check in docs/ut4-play (no network, no game): a throwaway ed25519 key signs a map index served
# from file://, a fake install tree has current / outdated / missing / foreign paks.  Run: scripts/test-play-maps.sh
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"; PLAY="$HERE/../docs/ut4-play"; VERIFY="$HERE/ut-verify.sh"
T="$(mktemp -d "${TMPDIR:-/tmp}/playmaps.XXXXXX")"; trap 'rm -rf "$T"' EXIT; cd "$T" || exit 1
fail=0; ok() { printf 'ok   %s\n' "$1"; }; bad() { printf 'FAIL %s\n' "$1"; fail=1; }
sha() { if command -v sha256sum >/dev/null; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }
ssh-keygen -q -t ed25519 -N '' -f key -C test >/dev/null || exit 1
if [ "$(uname -s)" = Darwin ]; then PLT=mac; SUF=MacNoEditor; B=inst/UnrealTournament.app/Contents/UE/UnrealTournament; mkdir -p inst/UnrealTournament.app
else PLT=linux; SUF=LinuxNoEditor; B=inst/LinuxNoEditor/UnrealTournament; mkdir -p inst/LinuxNoEditor; printf '#!/bin/sh\n' > inst/LinuxNoEditor/UnrealTournament.sh; chmod +x inst/LinuxNoEditor/UnrealTournament.sh; fi
TAG=maps-$PLT-v2; P=$B/Content/Paks; D=$B/Saved/Paks/DownloadedPaks; R=rel/$TAG
mkdir -p "$P" "$D" "$R"; echo 5.9 > inst/.ut-line; cp "$VERIFY" inst/.ut-verify.sh
echo "ut4-release namespaces=\"ut4-release\" $(cut -d' ' -f1,2 key.pub)" > inst/.ut-allowed-signers
for n in A B C D+x; do head -c 300000 /dev/urandom > "$R/$n-$SUF.pak"; done
cp "$R/A-$SUF.pak" "$P/"; head -c 1000 /dev/urandom > "$P/B-$SUF.pak"; head -c 300000 /dev/urandom > "$P/C-$SUF.pak"
head -c 5000 /dev/urandom > "$P/Foreign-$SUF.pak"; head -c 300000 /dev/urandom > "$D/C-$SUF.pak"
now=$(date +%s); { printf '{\n  "tag": "%s",\n  "sequence": %s,\n  "expires_epoch": %s,\n  "files": [\n' "$TAG" "$now" $((now+86400))
  first=1; for f in "$R"/*.pak; do [ $first = 1 ] || printf ',\n'; first=0; printf '    {"name": "%s", "sha256": "%s", "size": %s}' "$(basename "$f")" "$(sha "$f")" "$(wc -c < "$f" | tr -d ' ')"; done; printf '\n  ]\n}\n'; } > "$R/release-index.json"
ssh-keygen -q -Y sign -f key -n ut4-release "$R/release-index.json" || exit 1
export UT_RELEASE_BASE="file://$T/rel"
run() { bash "$PLAY" --dir "$T/inst" "$@" </dev/null 2>&1; }
foreign0=$(sha "$P/Foreign-$SUF.pak")

out="$(run --maps ask)"; echo "$out" | grep -q "1 new and 3 updated" && ok "detects 1 new, 3 updated (both folders)" || bad "detect: $out"
echo "$out" | grep -q "Run ut4-play --maps auto" && ok "no tty: only says how to fetch" || bad "no-tty message"
[ "$(sha "$P/B-$SUF.pak")" != "$(sha "$R/B-$SUF.pak")" ] && ok "nothing downloaded without a yes" || bad "downloaded without yes"
run --maps off | grep -qi "maps" && bad "--maps off prints" || ok "--maps off is silent"
out="$(run --maps auto)"; echo "$out" | grep -q "up to date" && ok "auto downloads and says up to date" || bad "auto: $out"
for n in A B C D+x; do [ "$(sha "$P/$n-$SUF.pak")" = "$(sha "$R/$n-$SUF.pak")" ] || bad "Content/Paks $n not current"; done
[ "$(sha "$D/C-$SUF.pak")" = "$(sha "$R/C-$SUF.pak")" ] && ok "all four current, DownloadedPaks copy replaced too" || bad "DownloadedPaks C"
[ "$(sha "$P/Foreign-$SUF.pak")" = "$foreign0" ] && ok "pak not in the index untouched" || bad "foreign pak changed"
ls "$P" "$D" | grep -q '\.part' && bad ".part left behind" || ok "no .part files left"
UT4_PLAY_DEBUG=1 bash "$PLAY" --dir "$T/inst" --maps auto </dev/null 2>&1 | grep -q "all maps current" && ok "second start: nothing to do" || bad "second start"
# a served pak that does not match the signed hash is refused and the old file stays
echo old >> "$P/B-$SUF.pak"; before=$(sha "$P/B-$SUF.pak"); echo evil >> "$R/B-$SUF.pak"
out="$(run --maps auto)"; echo "$out" | grep -q "could not be fetched or failed the signed check" && [ "$(sha "$P/B-$SUF.pak")" = "$before" ] && ok "tampered download refused, old file kept" || bad "tamper: $out"
# bad signature: maps left alone
cp "$R/release-index.json" idx.good; echo x >> "$R/release-index.json"; out="$(run --maps auto)"; echo "$out" | grep -q "could not be verified" && ok "bad signature: warns, no download" || bad "badsig: $out"
# no maps installed (installer --no-maps): silent
cp idx.good "$R/release-index.json"; rm -f "$P"/*"$SUF.pak"; run --maps auto | grep -qi "maps" && bad "no maps installed: not silent" || ok "no maps installed (opt-out): silent"
[ $fail = 0 ] && echo "ALL OK" || { echo "FAILED"; exit 1; }
