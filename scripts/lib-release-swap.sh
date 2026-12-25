#!/usr/bin/env bash
# lib-release-swap.sh - safe replacement of release assets (sourced by promote-to-stable.sh and
# release59/publish-client-59.sh). Rule: a live release is never left without its signed index, and
# nothing live is touched until every new asset has landed and been verified.
#
#   rs_init <api-url> <uploads-url> <token>      (urls up to .../repos/<owner>/<repo>)
#   rs_upload_tmp <rid> <name> <file>   upload as "<name>.promote-tmp" (stall-protected, 5 tries), then verify its size
#                                       (and digest when the API reports one). On failure prints
#                                       "ERROR upload FAILED: <name> (<reason>)" to stderr and records it.
#   rs_swap <rid> <name>                replace the live asset <name> with its verified tmp upload (delete + rename)
#   rs_clean_tmp <rid>                  delete leftover *.promote-tmp assets
#   rs_drop_index <rid>                 delete release-index.json and .sig (call right before swapping, then re-sign)
#   rs_errors                           the recorded failures, one per line
# Env: UT_RETRY_SLEEP (default 4), UT_STALL_SECS (default 180), UT_UPLOAD_MAX_SECS (default 1800)
RS_ERRS=""
rs_init() { RS_API="$1"; RS_UP="$2"; RS_TOKEN="$3"; }
rs_gh()   { curl -s -H "Authorization: token $RS_TOKEN" "$@"; }
rs_fail() { RS_ERRS="${RS_ERRS}ERROR upload FAILED: $1 ($2)
"; echo "ERROR upload FAILED: $1 ($2)" >&2; }
rs_errors() { printf '%s' "$RS_ERRS"; }
rs_asset_field() { # <rid> <name> <jq field>
  rs_gh "$RS_API/releases/$1/assets?per_page=100" | jq -r --arg n "$2" ".[]|select(.name==\$n)|$3 // empty"; }
rs_delete_named() { local id; id=$(rs_asset_field "$1" "$2" .id); [ -n "$id" ] && rs_gh -X DELETE "$RS_API/releases/assets/$id" >/dev/null; return 0; }
rs_sha256() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }

rs_upload_tmp() {
  local rid="$1" name="$2" file="$3" tmp="$2.promote-tmp" att code crc why="no attempt" want got dg
  want=$(wc -c < "$file" | tr -d ' ')
  for att in 1 2 3 4 5; do
    rs_delete_named "$rid" "$tmp"
    code=$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 30 --speed-limit 10240 --speed-time "${UT_STALL_SECS:-180}" --max-time "${UT_UPLOAD_MAX_SECS:-1800}" \
      -H "Authorization: token $RS_TOKEN" -H "Content-Type: application/octet-stream" \
      --data-binary @"$file" "$RS_UP/releases/$rid/assets?name=$tmp"); crc=$?
    if [ "$code" = 201 ]; then
      got=$(rs_asset_field "$rid" "$tmp" .size)
      if [ "$got" = "$want" ]; then
        dg=$(rs_asset_field "$rid" "$tmp" .digest)
        if [ -z "$dg" ] || [ "$dg" = "sha256:$(rs_sha256 "$file")" ]; then return 0; fi
        why="digest mismatch after upload"
      else why="size mismatch after upload: API reports ${got:-none}, local $want"; fi
    elif [ "$code" = 000 ]; then why="stall/transport failure, curl rc=$crc"
    else why="HTTP $code"; fi
    sleep "${UT_RETRY_SLEEP:-4}"
  done
  rs_delete_named "$rid" "$tmp"
  rs_fail "$name" "$why after 5 attempts"; return 1
}

rs_swap() { # <rid> <name>
  local rid="$1" name="$2" tid
  tid=$(rs_asset_field "$rid" "$name.promote-tmp" .id); [ -n "$tid" ] || { rs_fail "$name" "verified tmp upload vanished before swap"; return 1; }
  rs_delete_named "$rid" "$name"
  if [ "$(rs_gh -X PATCH "$RS_API/releases/assets/$tid" -d "{\"name\":\"$name\"}" | jq -r .name)" != "$name" ]; then
    rs_fail "$name" "rename from tmp failed"; return 1; fi
}
rs_clean_tmp() { local id; rs_gh "$RS_API/releases/$1/assets?per_page=100" | jq -r '.[]|select(.name|endswith(".promote-tmp"))|.id' | while read -r id; do rs_gh -X DELETE "$RS_API/releases/assets/$id" >/dev/null; done; }
rs_drop_index() { rs_delete_named "$1" release-index.json; rs_delete_named "$1" release-index.json.sig; }
