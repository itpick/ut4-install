# Release channels: stable & nightly

The installer serves two channels per platform. Both reference the **same shared
content-addressed block store** (`client-<plat>-store`) and the same map paks
(`maps-<plat>-v1`); only the per-build manifest + bulk tarball differ.

| Channel   | Release tag              | Who gets it                                   |
|-----------|--------------------------|-----------------------------------------------|
| `stable`  | `client-<plat>-stable`   | **installer default** — tested, promoted builds |
| `nightly` | `client-<plat>-nightly`  | opt-in (`--nightly` / `-Nightly` / `UT_CHANNEL=nightly`) — latest dev build |

`<plat>` is `mac`, `linux`, or `win64`.

## Users

```bash
# stable (default)
curl -fsSL https://ut4-hub.github.io/ut4-install/install.command | bash
# nightly
curl -fsSL https://ut4-hub.github.io/ut4-install/install.command | bash -s -- --nightly
```
```powershell
irm https://ut4-hub.github.io/ut4-install/install.ps1 | iex                                   # stable
& ([scriptblock]::Create((irm https://ut4-hub.github.io/ut4-install/install.ps1))) -Nightly    # nightly
```

Switching channels re-runs incrementally: only files whose hash changed download,
because the block store is shared. `DOWNLOAD_BASE` / `-DownloadBase` (or
`UT_DOWNLOAD_BASE`) still pins an explicit release tag and overrides the channel.

## Maintainers — publishing flow

1. **Publish a new build to nightly.** Point the ship scripts at the nightly tag:
   - store/incremental: `make-store-manifest.sh <staged_dir> <plat> nightly [PREFIX]`
     (uploads only new blocks to `client-<plat>-store`, writes the manifest to
     `client-<plat>-nightly`). Prefix: none for mac, `LinuxNoEditor` for linux, `""` for win64.
   - bulk tarball: split + upload `ut4-client-<plat>.tar.zst.part-*` to `client-<plat>-nightly`.
   The nixtop reship scripts (`linux-reship-full.sh`, `win-reship2.sh`, …) already target nightly.

2. **Test the nightly build.** At minimum, confirm the pak carries a complete global
   shader library (a truncated one crashes at launch — "Could not load section 0 of N
   of the global shadermap"):
   `UnrealPak <client>.pak -List | grep -i GlobalShaderCache` → present at full size (~32 MB).

3. **Promote to stable** once verified:
   ```bash
   scripts/promote-to-stable.sh <mac|linux|win64>      # mirrors nightly -> stable
   ```
   This mirrors the nightly manifest + tar parts onto `client-<plat>-stable`. The block
   store is untouched (shared), so promotion never re-uploads blocks.

The one-time initial pin (2026-08-01) renamed the legacy `client-<plat>-5.8` releases to
`client-<plat>-stable`; those `-5.8` tags are retired.

## Signing

Every channel release also carries `release-index.json` + `.sig` (see [SIGNING.md](SIGNING.md)). `make-store-manifest.sh`
and `promote-to-stable.sh` sign automatically; anything else that changes a release must run
`scripts/sign-release.sh <plat> <channel>` afterwards.

## Game lines: UE 5.8 and UE 5.9

Two game lines are published side by side. They have **different network versions** (5.8 = 55116800,
5.9 = 59000000), so a 5.9 client cannot join a 5.8 server and the master server lists each only to
the matching build. 5.9 is a **fresh install** in its own folder; it never replaces a 5.8 install.

| | UE 5.8 (live, default today) | UE 5.9 |
|---|---|---|
| Client channels | `client-<plat>-stable`, `client-<plat>-nightly` | `client-<plat>-59-stable`, `client-<plat>-59-nightly` |
| Block store | `client-<plat>-store` | `client-<plat>-store-59` |
| Map paks | `maps-<plat>-v1` (`win` for Windows) | `maps-<plat>-v2` |
| Install folder | `~/UnrealTournament58` | `~/UnrealTournament59` |
| Installer flag | `--line 5.8` / `UT_LINE=5.8` / `-Line 5.8` | `--line 5.9` / `UT_LINE=5.9` / `-Line 5.9` |
| Server image | `ut4-install:server-5.8-hubfix` | `ut4-install:server-5.9` |

Why separate tags instead of reusing `client-<plat>-nightly`: the 5.8 nightly keeps receiving 5.8 builds
and people on `--nightly` must not be moved to a different engine by a publish; a separate store lets the
5.8 store be retired later without touching 5.9. The mechanics are the same: the channel name is
`59-nightly` / `59-stable`, every script already takes the channel as an argument, and the few scripts
that had a fixed tag now derive the 5.9 names (`make-store-manifest.sh`, `sync-client.*`,
`promote-to-stable.sh`, `sign-release.sh`).

Installer behavior: the default line is `DEFAULT_LINE` at the top of each installer (still `5.8`). A 5.9
run prints a notice, installs into `UnrealTournament59`, installs `maps-<plat>-v2`, and refuses to touch
a folder that holds the other line unless `--allow-line-change` is given. `ut4-play` uses exchange-code
login for 5.9 installs. See [RELEASE-5.9.md](RELEASE-5.9.md) for the publishing runbook and how to flip
the default.
