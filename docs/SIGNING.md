# Signed releases

Every release the installers read from (`client-<plat>-{stable,nightly,store}`, `maps-<plat>-v1`, and for UE 5.9 `client-<plat>-{59-stable,59-nightly,store-59}`, `maps-<plat>-v2`)
carries a **signed release index**. Installers verify it before trusting anything else, so a
tampered mirror, a hostile network, or a swapped release asset is caught instead of installed.

The idea (signed manifest + sha256 pinning + anti-rollback) follows netcodeplus-launcher's signed
update manifests.

## What is signed

`release-index.json` + `release-index.json.sig`, uploaded to the release itself:

```json
{
  "schema": 1, "tag": "client-linux-stable", "platform": "linux", "channel": "stable",
  "sequence": 1798079902,
  "issued": "...Z", "issued_epoch": 1798079902,
  "expires": "...Z", "expires_epoch": 1805855902,
  "files": [
    {"name": "manifest.tsv", "sha256": "...", "size": 34142},
    {"name": "ut4-client-linux.tar.zst.part-aa", "sha256": "...", "size": 1992294400}
  ]
}
```

It pins the sha256 of **every asset on the release**: `manifest.tsv` / `manifest.json`, the client
archive parts, or (for `maps-*`) every map `.pak`. The `*-store` index pins every block.

What the installers do, in order:

1. Fetch the index + signature (GitHub first; the mirror is only a fallback for the index itself).
2. `ssh-keygen -Y verify` against the trusted key(s) embedded in the installer.
3. Reject if: the signature is invalid, `tag` is not the release being installed (replay of another
   channel's index), `expires_epoch` has passed, or `sequence` is lower than the last one seen for
   that tag (**anti-rollback**, remembered per install dir in `<install dir>/.ut-seq/seq-<tag>`).
4. Check what they download against the signed hashes: the manifest (incremental path; the manifest
   in turn pins every file, and every file is checked after assembly), each archive part (bulk
   path; the set of parts must also equal the signed list), each map pak. Anything on the server
   that is not in the signed index (e.g. an extra `.pak`) is skipped. This covers `UT_MIRROR_BASE`
   too: a mirror serving a bad copy is rejected and the file is re-fetched from GitHub.

## Soft mode now, strict later

| Situation | soft (default today) | strict (`UT_REQUIRE_SIGNATURE=1`) |
|---|---|---|
| Release has no index / signature yet | warn, continue unverified | refuse |
| `ssh-keygen` (OpenSSH >= 8.1) missing, or verifier script unreachable | warn, continue unverified | refuse |
| Signature present but invalid / expired / rolled back / wrong tag / hash mismatch | **refuse** | **refuse** |

A *present but bad* signature is always fatal: that is the attack the feature exists for. Soft mode
only tolerates the *absence* of a signature, which is what lets the rollout be non-breaking.

**Turning strict on for everyone** once every channel is signed (see the checklist below): change
the default in the three installers, one line each, and push:

* `docs/install.sh` and `docs/install.command`: `REQUIRE_SIG_DEFAULT=1`
* `docs/install.ps1`: `$RequireSigDefault = 1`

Users can always override per run: `UT_REQUIRE_SIGNATURE=1` (strict) or `=0` (soft).
Also set `UT_SIGN_REQUIRED=1` for publishers (below) at that point, so an unsigned publish fails
loudly instead of producing a release strict installers refuse.

## Why OpenSSH signatures

Requirement: verify natively on Linux, macOS and Windows with **no new dependency**.

| Option | Linux | macOS | Windows | Verdict |
|---|---|---|---|---|
| **OpenSSH `ssh-keygen -Y sign/verify`** (Ed25519) | in every distro (>= 8.1) | in the base OS | in the OS as the optional "OpenSSH Client" feature (on by default since 1809/11); verified on 9.5 | **chosen** |
| minisign | not installed by default | not installed by default | not available | needs a download = new dependency, and a new trust problem for fetching it |
| `openssl pkeyutl -verify` (Ed25519) | usually present | macOS ships LibreSSL, whose `openssl` **cannot** do raw Ed25519 verification | no | not portable |
| GPG | common | not installed | not installed | heavy, keyring state, no |
| PowerShell/.NET | n/a | n/a | .NET Framework 4.x has no Ed25519 | no |

OpenSSH signatures also give namespaces (`ut4-release`, so a signature made for another purpose
with the same key never validates here), `allowed_signers` with multiple keys and `valid-before`
(for rotation), and an armored text signature that is trivial to upload next to the index.

Tested: macOS (OpenSSH 10.2), Linux (OpenSSH 10.5), Windows 11 built-in
`C:\Windows\System32\OpenSSH\ssh-keygen.exe` (9.5, Windows PowerShell 5.1).
Note: the Windows `ssh-keygen -Y verify` hung when its stdio was a pipe and the signature was bad,
so `scripts/ut-verify.ps1` runs it through `cmd.exe` file redirection with a 60 s kill timeout.

## Keys

* **Public key(s)** (committed): `allowed_signers` (repo root, also served as `docs/allowed_signers`),
  and embedded in `docs/install.sh`, `docs/install.command`, `docs/install.ps1` (that embedded copy
  is the trust anchor; the installer writes it to `<install dir>/.ut-allowed-signers` and the
  verifier scripts, which are fetched from `main`, never fetch a key).
  `tests/signing/run.sh` checks the three embedded copies match the file.
* **Private key**: `~/.config/ut4-release-signing/ut4_release_ed25519` on the maintainer's Mac
  (mode 600, no passphrase), **never committed or printed**. Copy it to offline storage (password
  manager attachment, encrypted USB). The same key is the GitHub Actions secret
  `UT4_RELEASE_SIGNING_KEY` on `ut4-hub/ut4-install` (so the workflows can sign); GitHub secrets
  cannot be read back, so the offline copy is the only backup.
* Key id (fingerprint): `SHA256:/cO6RhzopincT5Stiqtc9Ql7BObE0LZ997wSTxwlDAc` (`ut4-release-2026`).

### Rotation

`allowed_signers` can list several keys under the same principal (`ut4-release`); a signature by
any listed key verifies.

1. Generate the new key: `ssh-keygen -t ed25519 -N '' -C ut4-release-2027 -f ut4_release_ed25519_2027`.
2. **Add** its line to `allowed_signers`, `docs/allowed_signers` and the three installers. Do not
   remove the old line yet. Merge and let the installers reach users (Pages is live immediately;
   players re-run installers rarely, so give it a long overlap: months).
3. Switch signing to the new key: update the `UT4_RELEASE_SIGNING_KEY` secret and your local file,
   re-run `scripts/sign-release.sh` for every release (or the *Refresh signed release indexes*
   workflow).
4. After the overlap, remove the old line (or give it `valid-before="YYYYMMDD"` to retire it on
   a date) in a later PR.

Compromised key: remove it immediately from the installers and `allowed_signers`, sign with a new
key, and tell people to re-run the installer (anything older that still trusts the old key keeps
trusting it; this is why overlap is a trade-off).

## Publishing and signing

`scripts/sign-release.sh <plat> <channel>` builds the index from the release's current assets
(`gh release view --json assets`; sha256s come from GitHub's asset digests, so no GB downloads;
the manifests are downloaded and hashed, and cross-checked with the digest), signs it, checks
the signature against `allowed_signers`, then uploads `release-index.json` and `.sig` (replacing a
previous index; no other asset is touched).

```
scripts/sign-release.sh linux stable     # client-linux-stable
scripts/sign-release.sh mac   nightly    # client-mac-nightly
scripts/sign-release.sh win64 store      # client-win64-store
scripts/sign-release.sh win   maps       # maps-win-v1 (also mac, linux)
scripts/sign-release.sh linux 59-nightly # UE 5.9: client-linux-59-nightly (also 59-stable, store-59)
scripts/sign-release.sh win   maps59     # UE 5.9: maps-win-v2
```

Sequence = max(previous + 1, now); expiry = now + `UT_SIG_VALID_DAYS` (default 90).
Key lookup: `UT_SIGN_KEY_FILE`, else `UT4_RELEASE_SIGNING_KEY` (the key text), else the default path.

Hooks (an index must always match the assets, so every publisher **removes the index before it
changes the release** and **re-signs when it is done**; in between the release reads as unsigned):

* `make-store-manifest.sh` signs the build tag and the store after publishing the manifests.
* `promote-to-stable.sh` does not mirror the nightly index (it is bound to the nightly tag); it
  re-signs `client-<plat>-stable` after the promotion.
* `split-oci-client-release.yml` signs `client-<plat>-5.8` after uploading parts (if the secret is set).
* `resign-release-indexes.yml` runs on the 1st and 15th and re-signs every release that *already*
  has an index (fresh sequence and expiry) so indexes never lapse. It skips a release that has no
  index (a publisher is mid-update). If it ever stops running, indexes expire after 90 days and
  installers refuse them: watch for a failing run.
* Anything that uploads assets to a release by hand must run `sign-release.sh` afterwards.

If signing is not possible the publish scripts warn and leave the release unsigned (soft mode
tolerates that). `UT_SIGN_REQUIRED=1` makes it fatal.

## Test hooks (env)

`UT_REQUIRE_SIGNATURE` (0/1), `UT_RELEASE_BASE` (default `https://github.com/<repo>/releases/download`),
`UT_RAW_BASE` (helper scripts), `UT_API_BASE` (GitHub API for the maps listing), `UT_NOW` (epoch
override for expiry tests), `UT_REPO`. All accept `file://` for offline tests.

## Tests

* `tests/signing/run.sh`: bash (3.2 and 5): library cases, `sync-client.sh`, and the platform
  installer end to end (incremental, bulk archive, maps) against a stub release tree with a
  throwaway key: valid, tampered, expired, rollback, wrong key / namespace, replayed tag,
  missing signature in soft and strict mode, mirror serving a bad copy.
* `tests/signing/run-windows.sh`: the same matrix for `install.ps1` / `sync-client.ps1` on Windows
  PowerShell 5.1 over HTTP (see the header for the environment variables).

## Rollout checklist (soft -> strict)

1. Every channel signed: `client-{linux,mac,win64}-{stable,nightly,store}` and `maps-{linux,mac,win}-v1`.
   Check: each release page has `release-index.json` + `.sig`.
2. The scheduled refresh has run successfully at least once.
3. Publishers have the key available (CI secret, maintainer machine) and a publish → promote cycle
   has been seen to leave releases signed.
4. Run all three installers against the live releases once with `UT_REQUIRE_SIGNATURE=1`.
5. Flip the three defaults (above), merge, re-test the live installers, announce.
   Old cached installers keep working in soft mode until users fetch the new one.
