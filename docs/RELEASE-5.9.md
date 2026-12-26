# Releasing UE 5.9: end-to-end runbook

Cook -> stage -> package -> publish to **nightly** -> test -> promote -> flip the installer default.
Nothing here changes the live 5.8 releases: 5.9 has its own tags, store, map release and install folder.
Every publish script is a **dry run unless you pass `--publish`**.

## 0. What 5.9 is (and is not)

* Network version (changelist) **59000000**; 5.8 is 55116800. Servers advertise it as the session attribute
  `UT_SERVERVERSION_s`, and the **client** drops sessions whose version differs from its own before pinging them,
  so 5.9 clients only see 5.9 servers and the reverse. The master does not separate them: it lists all servers
  (its `BuildUniqueID` field holds the default `256652735` for everything, and the web server list does not show the
  version). Nothing in UT4MasterServer needs to change for 5.9 to work (checked on `main` fba1c18 and against the
  live database on 2026-12-24); quick-play with no build id given would match any version.
* It is a **fresh install** (`~/UnrealTournament59`, `%USERPROFILE%\UnrealTournament59`); 5.8 installs are
  never updated or removed by a 5.9 run. The installers refuse to cross lines inside one folder unless
  `--allow-line-change` is passed.
* The installer **default stays 5.8** until step 7.

### Tag scheme

| Purpose | Tag |
|---|---|
| 5.9 client, dev channel / promoted channel | `client-<plat>-59-nightly` / `client-<plat>-59-stable` |
| 5.9 block store (append-only, content addressed) | `client-<plat>-store-59` |
| 5.9 map paks | `maps-<plat>-v2` (`<plat>` = `linux`, `mac`, `win`) |
| 5.9 dedicated server image | `ghcr.io/ut4-hub/ut4-install:server-5.9` |

`<plat>` for client tags is `linux`, `mac`, `win64`. 5.8 tags (`client-<plat>-{stable,nightly,store}`,
`maps-<plat>-v1`) are untouched. All 5.9 releases are created as prereleases (never "Latest"), and are signed
like the 5.8 ones (`release-index.json` + `.sig`, docs/SIGNING.md); `resign-release-indexes.yml` refreshes them.

## 1. Cook

The map list is `scripts/release59/maps-59.txt` (sections `[base]`, `[downloads]`, `[community]`, `[risky]`).
`[base]` (7 maps) is cooked into the client pak; every `[downloads]` map becomes its own downloadable pak.
`DM-Underland` is `[risky]`: it crashed the 5.8 cook (docs/PORT-DEBT.md), so it is cooked in its own pass and
a failure there only leaves a gap (report it, ship the rest). The non-stock `[community]` maps belong to the
map-conversion work and are not cooked by these scripts unless `COMMUNITY=1`.

| Platform | Where it must run | Command |
|---|---|---|
| Linux | host-b `/mnt/nvme/ut4` (docker, shared DDC, `--network none`) | `bash /mnt/nvme/ut4/cook-59-full.sh client` (copy of `scripts/release59/cook-59-full.sh`) |
| Win64 | the build VM (`G:\UE59`); the Linux editor cannot cook D3D shaders | `scripts/release59/cook-win64.txt` |
| Mac | the Mac that owns `/Volumes/UE59Mac`; Metal shaders | `scripts/release59/cook-mac.txt` |

Each cook runs three passes: (1) cook+stage+pak the 7 base maps = the thin client in `Saved/StagedBuilds/<Platform>`;
(2) cook all stock maps into `Saved/Cooked/<Platform>` (`-iterate`, keeps pass 1); (3) DM-Underland alone.
The dedicated-server cook is a separate command (`cook-59-full.sh server`, see `server/docker/README.md`).

**BSP collision workaround (every cook, every platform).** A Lightmass build in our 5.9 editor gives all BSP body setups of a level
the same `BodySetupGuid` (`UBodySetup::InvalidatePhysicsData` + `UModelComponent` without `GetMeshId`), so once the level has >= 16384
BSP vertices they all share one physics DDC key and the cooked map has no floor collision (players fall through). Every cook command
in this runbook (`cook-59-full.sh`, `cook-mac.txt`, `cook-win64.txt`) therefore passes
`-ini:Engine:[ConsoleVariables]:p.BodySetupSkipDDCThreshold=2000000000`, which builds body setups locally instead. Keep it on any
ad-hoc cook of a relit map (DM-DeckTest is only shippable cooked this way). Remove it only on an engine with the BSP guid fix.

**Cooking a modified map without touching the shared trees (Mac).** A scratch project directory with symlinked content is not enough:
the cooker still reads `../../../UnrealTournament/Content/...` of the real project (a baked map cooked to the OLD lighting, 126,500,864-byte
`_BuiltData.ubulk`, and the client showed 2638 unbuilt primitives). Make a scratch engine root instead: `cp -cR` (APFS clone, free) of `Engine/`, plus a
project directory that is itself named `UnrealTournament` (clones of Binaries/Build/Config/Source, a Content dir of symlinks with the changed files as real
copies), run `RunUAT.sh` from that root. Verify with the client console command `DumpUnbuiltLightInteractions` (0 lights / 0 primitives expected).

## 2. Per-map paks (the downloadable map set)

```bash
# Linux (host-b)
bash /mnt/nvme/ut4/build-all-paks-59.sh Linux      # -> /mnt/nvme/ut4/maps59-Linux/<Map>-LinuxNoEditor.pak + checksums-Linux.txt
# Mac (on the Mac)
E=/Volumes/UE59Mac/UnrealEngine OUT=/Volumes/UE59Mac/maps59-Mac bash scripts/release59/build-all-paks-59.sh Mac
# Windows (Git-Bash/WSL in the VM, or the manual recipe at the end of cook-win64.txt)
```

Rules the script enforces (`UUTGameEngine::CheckVersionOfPakFile`): the pak name must contain a dash
(`<Map>-<Plat>NoEditor.pak`), and it carries `<Map>-version.txt` = `59000000` + CRLF. Patch paks end `_P.pak`;
map paks are not patches. Maps that were not cooked are skipped with a warning, so list what is missing:
every platform must end with the same set (5.8 had gaps: CTF-Artifact on Windows, DM-DeckTest and DM-Underland on Mac).

```bash
ls maps59-Linux/*.pak | wc -l       # compare across the three platforms before publishing
```

### Base-pak contract for map builders

After the client cook, list what the always-installed base pak ships and publish it with the client:

```bash
scripts/release59/make-basepak-list.sh <UnrealPak> <staged>/UnrealTournament/Content/Paks/UnrealTournament-<Plat>.pak basepak-<plat>.txt
gh release upload client-<plat>-59-nightly basepak-<plat>.txt -R ut4-hub/ut4-install --clobber
```

Downloadable (and community) map paks must contain every package of their map that is **not** in this list. All three
platforms are cooked from the same `maps-59.txt`, so the lists must name the same packages (compare them after
stripping the platform-specific files; any other difference is a bug to understand before publishing). Treat a
published list as **stable**: changing the base set (different `[base]` maps, new engine content) means community map paks
must be repacked. Repacking is cheap, but every pak builder has to re-run.

### Map paks must be self-contained (closure)

A per-map pak holds the map package **plus every package it needs that the platform's base pak does not ship**. The
thin client's base pak only contains what the 7 base maps use; stock maps need more (ShellResources BSP materials, sky
curves, ...), and without them the engine logs `a dependent package ... was not available` and BSP surfaces render as the
default checker material (this shipped once in the first v2 paks). `build-all-paks-59.sh` therefore needs two inputs:

* `scripts/release59/closure/<Map>-closure.txt`: the dependency closure per map (platform independent), made with
  `scripts/release59/map_closure.py` run in the editor (`-run=pythonscript`, see its header; regenerate when stock content changes);
* `basepak-<plat>.txt`: the platform's base pak list (see "Base-pak contract" above). `BASEPAK=<file>` overrides the default.

Then **gate every pak** before publishing, with the thin client, offline:

```bash
tests/client/check-map-paks.sh -j 3 -o /mnt/nvme/ut4/mappak-check <staged thin client dir> <pak dir>     # Linux; exit != 0 on any FAIL
```

It mounts each pak alone (as the installer lays it out), loads the map with bots and fails on `dependent package ... was
not available`, `Failed to load Outer`, `Can't Find URL`, a crash or a map that never loads. Known-gone content can be
listed in `tests/client/map-pak-allowlist.txt` (regex per line, with a comment saying why).

## 3. Stage check (before publishing)

The staged directory is `UnrealTournament/Saved/StagedBuilds/<Linux|Mac|Windows>`. Check:

* `UnrealTournament.sh` (Linux) / `UnrealTournament.app` (Mac) / `UnrealTournament.exe` (Windows) at its root.
* The pak carries a complete global shader library (a truncated one crashes at launch):
  `UnrealPak <client>.pak -List | grep -i GlobalShaderCache` at full size (~32 MB).
* No `*.pdb`. Linux: `UnrealTournament.debug` / `.sym` are ~gigabytes and are excluded by default (`UT_EXCLUDE`).
* Mac: the installer re-signs the `.app` unsandboxed after install; a Universal build is not required for 5.9
  nightly (arm64 only works on Apple Silicon; Intel Macs need the Universal build before promoting).

## 4. Package and publish to nightly

Dry run first. It hashes and splits everything and writes a local `file://` release tree, with no network and no token:

```bash
cd ut4-install
# Linux (on host-b, bash 4+; needs jq, zstd)
scripts/release59/publish-client-59.sh linux /mnt/nvme/ut4/ue59/UnrealTournament/Saved/StagedBuilds/Linux
# Mac (Homebrew bash 5: macOS /bin/bash is 3.2)
/opt/homebrew/bin/bash scripts/release59/publish-client-59.sh mac /Volumes/UE59Mac/UnrealEngine/UnrealTournament/Saved/StagedBuilds/Mac
# Windows (Git-Bash/WSL)
scripts/release59/publish-client-59.sh win64 G:/UE59/UnrealTournament/Saved/StagedBuilds/Windows
```

The dry run prints the exact `UT_RELEASE_BASE=file://... bash docs/install.sh --line 5.9 --nightly` line to
install it from the local tree (soft mode warns that it is unsigned). When it looks right, publish for real.
This needs `gh` logged in (the scripts use `gh auth token`; or set `UT_GH_TOKEN`; never write the token to a file), and the signing key
(`~/.config/ut4-release-signing/`, or `UT4_RELEASE_SIGNING_KEY`):

```bash
scripts/release59/publish-client-59.sh --publish linux <staged dir>
scripts/release59/publish-maps-59.sh        linux /mnt/nvme/ut4/maps59-Linux          # dry run: names + sizes
scripts/release59/publish-maps-59.sh --publish linux /mnt/nvme/ut4/maps59-Linux
```

What `--publish` does: creates `client-<plat>-store-59` and `client-<plat>-59-nightly` (prereleases) if missing;
uploads only blocks the store does not have; writes `manifest.json`/`manifest.tsv`; uploads the bulk
`ut4-client-<plat>.tar.zst.part-*` fallback; signs the build tag and the store. The maps script validates
pak names (dash rule), skips paks already uploaded with the same size, then signs `maps-<plat>-v2`.
Windows maps use `<plat>` = `win` (`publish-maps-59.sh win <dir>`).

**Maps as they are built.** `maps-{linux,win,mac}-v2` already exist as prereleases (installers keep using v1 until
the flip). Push paks as soon as they are cooked with the shared helper, which every agent uses (stock and
converted maps alike):

```bash
scripts/publish-map-pak.sh linux /mnt/nvme/ut4/maps59-Linux/DM-Chill-LinuxNoEditor.pak [more.pak ...]   # upload + re-sign
scripts/publish-map-pak.sh --no-sign win a.pak b.pak ; scripts/publish-map-pak.sh --sign-only win         # batch, then sign once
scripts/publish-map-pak.sh --dry-run mac *.pak                                                            # validate only
```

It skips identical paks (by sha256), replaces changed ones, serialises signing with a lock, and re-signs if another
agent's upload landed meanwhile, so the signed index (the checksum list) always covers every pak. It needs `gh` access to
ut4-hub/ut4-install and the signing key on that machine (`~/.config/ut4-release-signing/`); on a build box without the key,
copy the paks to the Mac and run it there.

**Windows layout.** The 5.9 Windows stage root holds `Engine\`, `UnrealTournament\` and the `Manifest_*.txt` files; there is
no top-level `UnrealTournament.exe` (5.8 had a launcher stub there). The game is
`UnrealTournament\Binaries\Win64\UnrealTournament.exe`. For the 5.9 line `install.ps1` checks and prints that path, and
`ut4-play.ps1` looks for it after the 5.8 `UnrealTournament-Win64-Shipping.exe` locations (5.8 behaviour unchanged).
Publish with the stage dir itself (`StagedBuilds\Windows`, or the copy on the share) and no prefix; `UnrealTournament.pdb`
and `basepak-*.txt` are left out automatically.

Overrides: `UT_PREFIX` (manifest path prefix; Linux default `Linux`, since 5.9 stages as `Linux/` and the
installer launches `Linux/UnrealTournament.sh`), `UT_EXCLUDE`, `UT_SKIP_BULK=1`, `UT_SPLIT`.

## 5. Test the nightly

```bash
# macOS / Linux
curl -fsSL https://ut4-hub.github.io/ut4-install/install.sh | bash -s -- --line 5.9 --nightly        # install.command on macOS
# Windows
$env:UT_LINE="5.9"; $env:UT_CHANNEL="nightly"; irm https://ut4-hub.github.io/ut4-install/install.ps1 | iex
```

(These hit `main`: the 5.9-capable installers must be merged first. Until then run the file from the PR branch.)
Checklist: the notice is shown; the folder is `UnrealTournament59`; an existing `UnrealTournament58` is
byte-identical afterwards; `Release index signature OK` appears for `client-<plat>-59-nightly`, the store and
`maps-<plat>-v2`; the game starts and loads a map from each of base and downloads; `ut4-play` logs in with
`--auth exchange` (automatic for 5.9) and the client appears connected to the master; a 5.9 client sees the
5.9 hub and not the 5.8 one (and the reverse). Run the repo's tests too:

```bash
/bin/bash tests/release59/run.sh && /bin/bash tests/signing/run.sh        # bash 3.2 and 5
```

## 6. Promote to stable

```bash
UT_LINE=5.9 scripts/promote-to-stable.sh linux       # client-<plat>-59-nightly -> client-<plat>-59-stable, then signs it
UT_LINE=5.9 scripts/promote-to-stable.sh mac
UT_LINE=5.9 scripts/promote-to-stable.sh win64
```

Without `UT_LINE` the script promotes the 5.8 channels, exactly as before. The block store is shared by
both channels of one line, so promotion uploads no blocks.

## 7. Flip the installer default to 5.9

One line in each installer (the tests check that the diff is exactly one line):

| File | Change |
|---|---|
| `docs/install.sh`, `docs/install.command` | `DEFAULT_LINE="5.8"` -> `DEFAULT_LINE="5.9"` |
| `docs/install.ps1` | in the `param(` block: `$(if ($env:UT_LINE) { $env:UT_LINE } else { "5.8" })` -> `"5.9"` |

Then merge. From that moment a plain `curl ... | bash` / `irm ... | iex` installs 5.9 stable into
`UnrealTournament59`, and prints a note if it finds a 5.8 install ("untouched; run with `--line 5.8` to update it").
5.8 stays reachable with `--line 5.8` / `UT_LINE=5.8` / `-Line 5.8` and keeps getting its own releases.
Before the flip: all three platforms' `client-<plat>-59-stable` and `maps-<plat>-v2` exist and are signed,
the 5.9 hub is deployed (below), and the landing page (`docs/index.html`) text is updated.


**Per OS.** Each OS has its own installer, so each is flipped independently once that OS's 5.9 client is on
`client-<plat>-59-stable` (promoted from a tested nightly) and its stock maps are in `maps-<plat>-v2`.

| Installer | Default line | Notes |
|---|---|---|
| `docs/install.sh` (Linux) | 5.9 (flipped 2026-12-24) | `--line 5.8` / `UT_LINE=5.8` still installs 5.8 |
| `docs/install.command` (macOS) | 5.9 for Apple Silicon (flipped 2026-12-24) | flips for Apple Silicon only: while `MAC59_ARM64_ONLY=1` an Intel Mac that did not pick a line gets 5.8 with a notice, and `--line 5.9` on Intel is refused; set it to 0 when the Universal build is out |
| `docs/install.ps1` (Windows) | 5.9 (flipped 2026-12-24) | `-Line 5.8` / `UT_LINE=5.8` still installs 5.8 |

To undo a flip, change the same one line back; people who already installed 5.9 keep it.

## 8. Servers

* Image: `ghcr.io/ut4-hub/ut4-install:server-5.9`, built from `server/docker/` (PR #64; see its README for the build and
  self-hosting on 5.9). The server cook is `bash /mnt/nvme/ut4/cook-59-full.sh server` on host-b (stages
  `StagedBuilds/LinuxServer` with every map the hub can spawn, one ~930 MB pak); the image is built locally as
  `server-5.9-dev` (about 1.2 GB) and pushed as `server-5.9` only after the nightly passes. Merge the gitops PR
  only after that push, or the pod goes into ImagePullBackOff.
* Cluster: a 5.9 hub runs **beside** the 5.8 hub (gitops `clusters/pi-cluster/ut4/`, playit range 1245-1248).
  Cut-over: deploy the 5.9 hub when the 5.9 nightly is announced, keep the 5.8 hub running while 5.8 is the
  installer default, and retire it (scale to 0, then delete) a few weeks after the flip. Quick-play needs at
  least one always-on 5.9 server, because quick-play matches by build id.

## Operational notes (learned publishing the first Linux nightly)

* **Big uploads.** GitHub idles for more than 30 s after the last byte of a ~1 GB asset. The old 30 s curl stall window
  aborted those uploads (`http=000`, endless retries). It is now `UT_STALL_SECS` (default 180). Store blocks are split at
  `UT_SPLIT` (default 1.9 GB); on a home uplink use `UT_SPLIT=1000000000`.
* **Scratch space.** `package-client.sh` writes next to its output dir; a small/quota-limited `/tmp` made zstd fail.
  Set `TMPDIR` to a big disk for `make-store-manifest.sh` too.
* **Signing key stays on the Mac.** On a build box set `UT_SKIP_SIGN=1` for `publish-client-59.sh`, then on the Mac:
  `scripts/sign-release.sh <plat> 59-nightly && scripts/sign-release.sh <plat> store-59`. Upload `basepak-<plat>.txt`
  *before* signing, so the index lists it.
* **Tokens.** The scripts use `gh auth token` (or `UT_GH_TOKEN`). On a box without `gh`, pass the token on stdin into an
  env var for one command; never write it to a file.
* **Server image from host-b.** `docker push` and `docker save` fail there (containerd image store + legacy builder: blobs
  missing). Export the rootfs and push with crane: `docker create` + `docker export`, then
  `crane append -f rootfs.tar -t <ref>` and `crane mutate <ref> --entrypoint ... --user 1000 -w /server -e HOME=/server
  -e PATH=... -l ... --set-platform linux/amd64 -t <ref>`, with `DOCKER_CONFIG` in `/dev/shm`.
* **Shipped map list for the server (vote and hub map list).** The server only offers maps the clients can load; the list is
  `ShippedClientMapsList=a,b,c` under `[/Script/UnrealTournament.UTGameState]` in the server's Engine.ini (the hub launcher
  writes it, together with `-nowrite` on the hub command line). Generate it from the client paks of ALL three systems and check it in the release step:
  `UNREALPAK=<UnrealPak> python3 -I scripts/release59/shipped-maps.py gen <linux.pak> <win64.pak> <mac.pak>` (maps in every pak),
  and `... check <Engine.ini or the block> <each pak>` (exit 1 if a listed map is missing in a pak). For the VOTE list use `... vote --server <server pak> --base <linux pak> --base <win pak> --base <mac pak> --assets maps-linux-v2.json --assets maps-mac-v2.json --assets maps-win-v2.json --exclude exclude.txt --min-age-days N` (assets from `gh release view <tag> --json assets`): base maps plus maps in the server pak that are released on all three platforms, older than N days and not excluded (pulled maps, maps failing the bot check). Installers fetch maps only at install or when the installer is run again, so N is the delay new maps need to reach players. Do this whenever the
  client base pak changes; a stale list sends players to PackageMissing after a vote.
* **Base packages differ per platform.** Linux and macOS base paks hold different package sets (see the base-pak
  section): build map paks against the list of the platform they are for.

## Known issues in 5.9.0

* **12 stock materials fail to compile in the 5.9 cook** and render as the default material: MiddleTerrain (float3/float4
  mismatch in MF_Mud / MatLayerBlend_Standard; visible in CTF-TitanPass terrain), M_TubaWater (HDR cubemap sampled with
  the Color sampler type; DM-BioTower water), M_ShockRifle_Clean, M_Invis_Skin_Monster, M_86D_Robot_*, M_RobotMetal_TEMP(+_Team),
  M_NecrisMale_Body_MASTER_ALT_RK (missing/NULL textures), M_FluidSmoke_Unlit (ParticleSubUV without a texture),
  M_TaccomPost (SceneColor in a non-surface material). Fix planned for 5.9.1 as an idempotent editor-Python content fixer
  applied before the release cook (it changes base-pak content, so it is a base pak republish on all three OSes).
* **DM-Deadfall intermittent crash** (1 in 4 runs): `Assertion failed: !bPostEvaluatingAnimation` (engine `#if DO_CHECK checkf`, `SkeletalMeshComponent.cpp:3195`, PostAnimEvaluation re-entered for a character mesh); issue ut4-hub/UnrealTournament#9. We ship Development builds, where the check is fatal.
* **5.9.1 list:** (1) the material fixer above; (2) decide the shipped configuration: ship Shipping, or Development with the `.debug`/`.sym` symbols kept for crash triage; (3) the Deadfall re-entrancy; (4) the base pak's missing `/MeshModelingToolsetExp` material; (5) the Intel-graphics client memory growth below (run-time pipeline creation in the Vulkan driver path; glibc settings tested, none help).
* **Startup SIGSEGV** in `FSlateTextureAtlas::CopyDataIntoSlot` (via `SUTStyle::Initialize` -> `FSlateRHIResourceManager::LoadStyleResources`, a memcpy into the atlas buffer before any map loads): seen at least twice. Counts: 1 in 92 client runs visible in the host-b logs since 2026-12-24 (the 02:04 Korbin run, same as the first sighting at 1 in 73), plus the converter's re-check hit with the hotfix binary (its log is not on host-b/host-a). Passes on rerun, no oversized-brush warning. Treat the rate as unknown but around 1-2%; it is on the 5.9.1 list (build with symbols, `LogSlate Verbose`, check atlas size/stride for the failing brush).
* **Client memory growth on Linux with Intel graphics (Mesa Vulkan), under investigation.** Severe on UHD 630 (runs
  reach the test machine's memory limit). Less frequent on Iris Xe with the same build and Mesa version: in 13
  bot matches read so far, 10 stayed flat at 2.1-2.4 GB, two climbed (4.6 GB and at least 6.5 GB) and one was killed at
  its 12 GB limit after 160 s (another client was sharing the GPU in that run). In offscreen test clients on
  Intel UHD 630 the process grows by several GB within 2-4 minutes of a session on any map, stock included (FR-Fort,
  spectator, no bots, no test flags: from ~3 GB to over 12 GB). The engine heap, tracked GPU memory and object counts stay
  flat; the growth is glibc-malloc and shared memory, starting when the PSO precache threads go idle; with
  `r.PSOPrecaching=0` an idle session stays flat (~2.6 GB) but a bot match still grows. Likely inside the Vulkan driver
  while pipelines are created at run time. Not yet reproduced or ruled out in a normal windowed client, or on other GPU
  vendors. glibc settings (`MALLOC_ARENA_MAX=1`, `MALLOC_TRIM_THRESHOLD_`) do not keep it flat (the memory is genuinely held); on the 5.9.1 list as an engine item. If you see the game's memory
  climb steadily during a match on Linux, please report your GPU and driver.
* The base pak lacks one editor-plugin material that `LineSetComponentMaterial` references
  (`/MeshModelingToolsetExp/Materials/GetDisplacementVectorForDepthBias`); harmless, allowlisted in the map-pak gate.

## Rollback

* Bad nightly: re-run `publish-client-59.sh --publish` with the fixed build (manifest and parts are replaced,
  the index is re-signed). Blocks are append-only and content addressed, so old ones are harmless.
* Bad stable: promote an earlier nightly build again, or delete the `client-<plat>-59-stable` assets and re-publish.
* Bad flip: revert the one-line change; people who already installed 5.9 keep it.
* Signing key problems: docs/SIGNING.md.
