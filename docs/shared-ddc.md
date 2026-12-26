# Shared Unreal derived data cache (DDC)

> Hosts, users and addresses in this document are placeholders: host-a ... host-d are the maintainers' build hosts, `<ddc-host>` is the host that serves the cache,
> `<lan-subnet>` the LAN range allowed to mount it. The real values are local settings (not in git): `UT_DDC_HOST` in `local/ut4-local.env`
> (template `local/ut4-local.env.example`), or `C:\ut4\ddc-host.txt` on the Windows build VM.

Cooks, shader compiles, texture builds and map rebakes derive the same data on every machine. One shared
cache on the LAN lets each result be computed once and reused by every build host. Compiles do not use the
DDC; only editor, cook and bake runs do.

## Architecture

```
                 host-b  /mnt/nvme/ut4/ddc-shared   (bind-mounted at /mnt/ut4-ddc)
                      |  NFSv4  <lan-subnet>, all_squash -> uid/gid 1000
          +-----------+-----------+            SMB share "ut4-ddc", user ut4ddc, LAN only
   host-c   host-a   (host-d, later)        |
   /mnt/ut4-ddc  /mnt/ut4-ddc                  Windows build VM, Mac (optional)
```

Each machine keeps its **local** cache (UE Zen, first tier) and uses the share as a **second tier**. A read
that misses locally is looked up in the share and, on a hit, copied into the local cache; a freshly derived
entry is written to both.

Why a plain filesystem share and not a shared Zen/Cloud server:

* It works from Linux, Windows and Mac with nothing to run, and from containers started with `--network none`
  (the mount is host-side).
* UE 5.9 marks the FileSystem store *deprecated* ("will be removed in a future release", logged as a warning).
  The migration path is a shared `zenserver` on host-b: set `UE-ZenSharedDataCacheHost` /
  `-ZenSharedDataCacheHost=` (the `ZenShared` store is already in the default graph). Nothing else here
  changes. We keep the filesystem store until a release actually removes it.
* Cache keys include the engine version and target platform/format, so 5.8 and 5.9 entries coexist and Linux,
  Windows and Mac share what is platform independent (for example BC texture data).

### What UE 5.9 does and does not do (verified on the 5.9 tree)

* The 5.9 `Default` cache graph is `ProjectPak, EnginePak, ZenLocal, ZenShared, Cloud`. It has **no
  filesystem `Shared` store**, so `UE-SharedDataCachePath` alone does nothing. (The 5.8.4 `Default` graph
  does include `Local` and `Shared`.)
* The UT project used to carry 4.x style `[DerivedDataBackendGraph]` sections. Their presence forces the
  deprecated legacy graph, which has no Zen and ignored the path overrides. They are removed on `ue5.9-port`.
* **On Linux UE does not read the `UE-SharedDataCachePath` / `UE-LocalDataCachePath` environment variables**
  (verified: the variable is present in the process environment and ignored). Use the `-SharedDataCachePath=`
  / `-LocalDataCachePath=` command line, or the project ini. On Windows the env var is fine.
* A missing or unwritable shared path is logged and the store is disabled; the cook continues on the local
  cache (verified, see below).

## Hosts

| host | role | how it reaches the share |
|---|---|---|
| host-b | hosts the data | local dir `/mnt/nvme/ut4/ddc-shared`, bind mount `/mnt/ut4-ddc` (fstab `bind,nofail`) |
| host-c, host-a | clients | NFSv4 `<ddc-host>:/mnt/nvme/ut4/ddc-shared` at `/mnt/ut4-ddc` |
| Windows build VM | client | `\\<ddc-host>\ut4-ddc` (SMB) |
| Mac | optional client | `~/mnt/ut4-ddc` (SMB, mount on demand) |
| host-d | not joined | needs `fileSystems."/mnt/ut4-ddc"` (NFS, `nofail`) in its NixOS config |

The file `/mnt/ut4-ddc/.ut4-ddc` is a marker. All scripts only use the share when the marker is readable, so an
unmounted (empty) directory can never silently fill a root disk.

### host-b (server)

```
/etc/exports:  /mnt/nvme/ut4/ddc-shared <lan-subnet>(rw,async,no_subtree_check,all_squash,anonuid=1000,anongid=1000)
/etc/fstab:    /mnt/nvme/ut4/ddc-shared /mnt/ut4-ddc none bind,nofail 0 0
smb.conf:      [ut4-ddc] path=/mnt/nvme/ut4/ddc-shared, valid users=ut4ddc, force user=<owner>, hosts allow=<lan-subnet>
```

`ut4ddc` is a no-login system user that exists only as the Samba identity; files are written as `pick`.

### NFS clients (host-c/03)

```
/etc/fstab:
<ddc-host>:/mnt/nvme/ut4/ddc-shared /mnt/ut4-ddc nfs4 rw,nofail,_netdev,noatime,soft,timeo=30,retrans=2,x-systemd.automount,x-systemd.idle-timeout=0,x-systemd.mount-timeout=10 0 0
```

`soft` plus short timeouts means a dead server returns errors after a few seconds instead of hanging the build
forever; `x-systemd.automount` plus `nofail` means a host boots fine without the server.

### Windows

The password is **not** in this repository. It is in `C:\ut4\ddc-pass.txt` on the build VM (NTFS ACL: the build
user, Administrators and SYSTEM only). `scripts/shared-ddc/win-ddc-connect.ps1` (installed as
`C:\ut4\ddc-connect.ps1`) connects the share and sets `UE-SharedDataCachePath` for the current session. It
never fails: if the share is unreachable it says so and the build uses the local cache. (DPAPI / `cmdkey` do
not work in SSH or service sessions, which is why a plain ACL-protected file is used.)

For a build or cook:

```powershell
. C:\ut4\ddc-connect.ps1          # connects + sets UE-SharedDataCachePath for this session
```

Permanent for an interactive user: `setx UE-SharedDataCachePath \\<ddc-host>\ut4-ddc` (and run
`net use \\<ddc-host>\ut4-ddc /user:ut4ddc * /persistent:yes` once, typing the password).

### Mac

The password is in the login Keychain (service `ut4-ddc-smb`, account `ut4ddc`).
`scripts/shared-ddc/mac-ddc-mount.sh` mounts `~/mnt/ut4-ddc` if the LAN host is reachable and otherwise does
nothing (laptop). Shells cannot `export` a hyphenated name, so pass the path on the command line
(`-SharedDataCachePath=$HOME/mnt/ut4-ddc`) or launch with `env 'UE-SharedDataCachePath=/Users/<you>/mnt/ut4-ddc' <command>`.

## Wiring

**Project config (`ue5.9-port` branch).** `Config/DefaultEngine.ini` defines the default graph
`ProjectPak, EnginePak, ZenLocal, ZenShared, UTShared, Cloud` where `UTShared` is the engine `Shared` store with
`DeleteUnused=false`; `Config/Linux/LinuxEngine.ini` gives it the path `/mnt/ut4-ddc`. Windows and Mac supply the
path through `UE-SharedDataCachePath` / `-SharedDataCachePath=`. With no path the store disables itself, so a
machine that is not on the LAN is unaffected.

**Scripts on the Linux hosts.** `scripts/shared-ddc/ut4-ddc-env.sh` is sourced by the cook scripts
(`ut4_ddc_init <engine-root>`). It adds the bind mount and a `-AdditionalCookerOptions=-DDC=... -SharedDataCachePath=...`
argument for `RunUAT BuildCookRun`, choosing the right graph for 5.8 or 5.9, only if the marker is readable.
`ut4-map-converter` does the same through `MAPPORT_DDC=/mnt/ut4-ddc` in `mapport_host.env`.

**Not wired (and why).** The client test harness runs an already cooked client, and `extract_batch.sh` /
host-c's extraction worker are editor free: neither touches the DDC. `build-linux.yml` and
`build-windows.yml` only compile.

## Outage behaviour

Verified with host-b's exports in place:

| situation | result |
|---|---|
| share not mounted, helper used | helper logs `share not mounted ... using local DDC only`, cook runs on the local cache |
| `-SharedDataCachePath` points at a missing dir | `Path ... is not available and this cache store will be disabled`, commandlet exits 0 |
| host-b down while a client is running | `soft` NFS returns I/O errors after the timeout; UE treats them as cache misses, so builds slow down (re-derive) but do not fail. Restart the job to drop the dead store. |

## Cleanup and size policy

`/usr/local/sbin/ut4-ddc-prune.sh` on host-b (source: `scripts/shared-ddc/ut4-ddc-prune.sh`), run daily at
04:30 from `/etc/cron.d/ut4-ddc-prune`, log in `/var/log/ut4-ddc-prune.log`:

1. delete files not used for 30 days (UE touches a file whenever it reads it, so mtime is last use);
2. if the tree is still above 400 GB, delete least recently used files until it is below 320 GB.

Clients never delete from the share (`DeleteUnused=false`). Tune with `MAX_AGE_DAYS`, `CAP_GB`, `LOW_GB`.

## Measured effect

One map (DM-Outpost23, UE 5.8.4 tree, host-b, 9010 packages), each run starting with an empty local cache:

| run | local | shared | wall time | DDC get hit rate |
|---|---|---|---|---|
| cold | empty | empty (populated by this run) | 30 min 26 s (1826 s) | 17.8% (intra-run reuse only) |
| warm shared | empty (new machine) | populated, 3.5 GB | 65 s | 99.7% (24837 of 24912 shared gets hit) |
| share unmounted, local seeded | warm | not mounted | 65 s, exit 0 | 99.1% local; `HasSharedCache=false` |

That is a 28x speedup for a machine that has never built the map. Hit rates come from the `DDC Summary Stats` block
(`LogCookStats`) at the end of the cook log.
