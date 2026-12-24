# UT4 client test harness

Automated smoke + render test for a **cooked UT4 client** on Linux and Windows. For every map it
launches the client offline, drops into a bot match as a spectator, takes timed screenshots and
frame-time samples, exits cleanly, and then decides PASS / WARN / FAIL automatically.

```
tests/client/
  ut4test.sh        Linux runner      (docker + Mesa Vulkan by default, or --native)
  ut4test.ps1       Windows runner    (D3D12 WARP for GPU-less VMs, or native GPU)
  analyze.py        verdicts + summary.json + self-contained report.html (stdlib only)
  make_baseline.py  builds baseline.json from a UE cook log
  baseline.json     known cook-time errors (assets/patterns) so they are not reported as new
  maps.txt          default map list
```

## Usage

Linux (staged client dir has `Engine/` and `UnrealTournament/`):

```sh
tests/client/ut4test.sh [-o OUTDIR] [-r RUN_ID] [-s SECS] [-w WALL_SECS] [-i IMAGE] [-N] <client-dir> <maps.txt | Map[:Mode[:Bots]],...>
# e.g.
tests/client/ut4test.sh -o /mnt/nvme/ut4/clienttest /mnt/nvme/ut4/ue584/UnrealTournament/Saved/StagedBuilds/Linux tests/client/maps.txt
tests/client/ut4test.sh <client-dir> DM-Outpost23,CTF-Face:CTF
```

Windows (PowerShell):

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File tests\client\ut4test.ps1 -ClientDir F:\ut4ct\client -Maps tests\client\maps.txt -Rhi warp
# -Rhi warp (default) | d3d11warp | native      -Secs 60   -WallSec 600   -Offscreen $true
# -ShotCmd Shot   -Lite $true   (see "Windows without a GPU" below)
```

Output goes to `<OUTDIR>/<run-id>/`: `report.html` (screenshot thumbnails embedded, per-map verdict,
log excerpts), `summary.json`, and per-map folders with the raw logs, screenshots and CSV profile.

Map list format: `Map[:Mode[:BotFill]]`. Mode is inferred from the prefix (`DM-`, `CTF-`, `FR-` -> `FlagRun`).
Mode `none` just opens the map (used for the menu map `UT-Entry`; image variance checks are relaxed
because the menu UI is Slate and is not part of `HighResShot`).

Exit status is non-zero if any map FAILs, so it can gate CI.

## What a run does

* Launch: `<Map>?Game=<mode>?BotFill=N?SpectatorOnly=1 -windowed -ResX=1280 -ResY=720 -nosound -unattended -NOSPLASH -log -nocrashreports -NoCrashReportClient -RenderOffscreen -benchmark -fps=30 -benchmarkseconds=<secs+12>`.
  Fixed timestep makes the schedule deterministic: game time is frame-based even on slow software renderers.
* Timed actions use the CSV profiler's frame-indexed console commands
  (`-csvCaptureFrames=<frames> -csvExecCmds="frame:cmd,..."`): `HighResShot` at 1/3, 2/3 and the end of the window,
  `obj list class=UTBot` / `class=UTCharacter` for evidence that bots/characters exist, and `ViewNextPlayer`
  to keep the spectator camera on a bot. The CSV profile doubles as the frame-time source.
  (A console `quit` is deliberately not used: it would discard the CSV; `-benchmarkseconds` ends the run.)
* **Isolation**: Linux runs in a docker container with `--network none`; only the client dir is mounted (read-only,
  `Saved/` is a per-map writable dir). Windows runs add outbound/inbound firewall block rules for the exe.
  The crash reporter is disabled (`-nocrashreports`); no report can be uploaded.
* Why `SpectatorOnly=1`: with a human player in the match, UT stays in "Pre-Game" until the player readies up
  (a key press). A spectator lets the bots start the match by themselves and nothing can kill the camera.

## Pass / fail rules (per map)

FAIL (any):
* client does not start (GPU/RHI init failure shown in detail) or the map never logs `LoadMap`
* crash markers: `Fatal error`, `Assertion failed`, `Unhandled Exception`, `Caught signal`, `=== Critical error`,
  device-lost, access violation; or 10+ `Ensure condition failed`
* unclean exit (non-zero rc / no `LogExit: Exiting.`)
* fewer than 2 screenshots pass the pixel checks: mean luminance too low / >85% near-black,
  engine checkerboard / `WorldGridMaterial` look (near-grey frame dominated by two luma levels),
  >2% magenta (default material) pixels, or no variance (flat colour)
* no bots (`obj list class=UTBot` count 0) for game-mode maps

WARN: new (not in the cook baseline) `LogMaterial` warnings/errors, missing package/asset lines or
failed-import lines above thresholds; any ensure; individual flagged screenshots; avg fps < 5; no CSV.

Counts are split into *known* (the asset or pattern is listed in `baseline.json`, derived from the cook log)
and *new*. Rebuild the baseline from a fresh cook with
`make_baseline.py <cook.log> baseline.json`. Thresholds live in `analyze.py` (`DEFAULT_CFG`) and can be
overridden under `"thresholds"` in `baseline.json`.

## Viewpoint screenshot mode (`ut4view.sh`)

For checking a converted map's lighting and layout by eye. Linux only for now (the Windows/WARP variant comes with the 5.9 run).

```sh
tests/client/ut4view.sh [-P map.pak] [-p preview.jpg] [-R 1920x1080] [-S 45] [-o OUT] <client-dir> <Map> <viewpoints.json>
# e.g. stock map, no extra pak:
tests/client/ut4view.sh -o /tmp/vt /path/to/StagedBuilds/Linux DM-Chill tests/client/examples/viewpoints-DM-Chill.json
# converted map: mount its pak next to the client's paks, show the UTCC preview beside the shots
tests/client/ut4view.sh -P DM-Foo_P.pak -p previews/DM-Foo.jpg <client-dir> DM-Foo viewpoints-DM-Foo.json
```

`viewpoints.json` is a list (or `{"viewpoints": [...]}`) of `{"name", "loc": [x,y,z], "rot": [pitch,yaw,roll]}`. You can get
coordinates from the client with the console command `BugIt`, which logs a ready-made `BugItGo x y z pitch yaw roll` line.

Output in `<OUT>/<run-id>/<Map>/`: `shots/NN-<name>.png`, `contact.png` (contact sheet), `index.json` (gallery data: per
viewpoint name, requested and actually reached pose, screenshot path, pixel metrics, flags), `report.html` (original preview
beside each converted shot) and the raw `saved/` logs. The extra pak(s) are hard-linked into a per-run Paks dir; the client dir
is never modified. Runs with no network, no bots, no crash reporter.

How it positions the camera (all of this was needed; `BugItGo` alone does not work for a UT spectator):
* **No bots** (`?ForceNoBots=1`; `BotFill=0` is overridden offline) and the match is started with `ke * StartMatch`.
* The camera is a **real player** with `?ForceRespawn=1`, not a spectator: the UT spectator uses a chase/auto camera that
  ignores the pawn's position. The runner waits 700 frames (about 23 s) so the match intro/line-up camera is finished.
* `set CharacterMovementComponent GravityScale 0` stops the pawn falling between the teleport and the shot, `God` stops
  nothing from killing it, `ShowFlag.SkeletalMeshes 0` hides the first-person weapon, `ShowHUD` hides the HUD.
  Caveat: skeletal meshes in the map itself (animated props) are hidden in these shots too.
* Each viewpoint: `BugItGo` at frame F, `BugIt` (logs the pose actually reached) and `HighResShot` at F+`-S` (default 45 frames
  at a fixed 30 fps, long enough for streaming and eye adaptation). `view_report.py` flags viewpoints that ended more than
  100 uu or 10 degrees from the request, black/flat/checkerboard/magenta shots, and a map that did not load or crashed.
* `UT4VIEW_WARM=<frames>` changes the warm-up, `UT4VIEW_EXTRA_CMDS="frame:cmd,..."` injects extra timed console commands.

## Windows without a GPU (QXL VM, `-Rhi warp`)

Findings from runs w1-w11 of the 5.8 shipped client on the GPU-less build VM (Win11, 14 vCPU, 20 GB). The 5.8
Windows runs were stopped after w11; start the 5.9 Windows run from these settings.

* Plain D3D12/D3D11 fail ("D3D11-compatible GPU required"). **`-warp` works**: D3D12 WARP ("Microsoft Basic Render Driver",
  FL 12_1, SM 6.7) is picked up, the engine initialises, the map loads, bots spawn (4 UTBot) and 3 good screenshots
  are produced (w8: mean luma 104-154, std 56-72).
* **`-d3d11 -warp` does not work**: "Failed to choose a D3D11 Adapter" (the D3D11 RHI ignores `-warp`).
* The VM session has no interactive desktop, so swap-chain creation fails (`DXGI_ERROR_NOT_CURRENTLY_AVAILABLE`);
  the runner always adds `-RenderOffscreen`. Launch detached (`Win32_Process.Create`), not from the ssh session.
* WARP + the D3D12 residency manager dies with "Out of video memory" (`pSet->Open()` in D3D12Residency.h);
  the runner adds `-ini:Engine:[SystemSettings]:D3D12.ResidencyManagement=0`.
* WARP is very slow and memory hungry: 10-15 GB resident at full quality, and the game thread then times out after 120 s
  waiting for the render thread. `-Lite $true` (default for warp) renders at 640x360 with Lumen/Nanite/VSM/AA/DOF/bloom
  off, a 400 MB texture pool and `g.TimeoutForBlockOnRenderFence=3600000`.
* Timing: roughly 1-6 s/frame. With `-Secs 6` (180 frames) the 3 shots arrive after about 6 minutes; afterwards the run
  crawls, so on software renderers the runner sends a console `quit` 8 frames after the last shot and uses
  `-benchmarkseconds=Secs+2`. Without that, runs only ended at the wall limit (2400 s in w8, 1500 s in w9) and were
  scored as unclean exits. No CSV/frame times are written in this mode (fps on WARP is meaningless).
  Use `-ShotCmd Shot` (backbuffer) and budget about 10 minutes per map.
* One unexplained startup crash on DM-Outpost23 (w9, first launch after UT-Entry): `Assertion failed: (Index >= 0) &
  (Index < ArrayNum) [Array.h:1339]`, index 32 into an array of size 11, right after the `PORTFIX: input applied on CDO`
  log line. It did not recur in w1-w8 or w11, and the Linux 5.8.4 client never showed it in about 10 launches.
  Not investigated further (no PDB for the shipped client).
* The client dir is modified (Saved/ is written), so run against a copy. Outbound traffic is blocked by firewall rules
  named `ut4test-block-*`.

## Environment notes

* Linux GPU in docker needs the render/video groups (`--group-add`, done automatically) and a Mesa Vulkan stack in the
  image (`ut4-mapport-editor:mesa24`). The Intel Iris Xe passes the engine's Vulkan SM5 profile check; llvmpipe does not.
* The harness only reads the client; never run it against a client dir you are about to ship (Windows runs write
  `Saved/` inside the client dir; copy it first).
