# Source me:  . /mnt/nvme/ut4/ut4-ddc-env.sh ; ut4_ddc_init <engine-root>
# Wires the LAN-shared UE derived data cache (picknode-02:/mnt/nvme/ut4/ddc-shared, mounted at /mnt/ut4-ddc) into
# docker-based UE runs. If the share is not really mounted everything below is empty => local DDC only.
# After init:
#   UT4_DDC_DOCKER   array of `docker run` args (bind mount)         "${UT4_DDC_DOCKER[@]}"
#   UT4_DDC_UE       string of UE command-line args (editor/commandlets)   $UT4_DDC_UE
#   UT4_DDC_UAT      array: BuildCookRun arg forwarding UT4_DDC_UE to the cooker   "${UT4_DDC_UAT[@]}"
# Why command-line args: UE on Linux ignores the UE-SharedDataCachePath env var, and the 5.8 project ini still pins
# the legacy cache graph, so the graph is selected explicitly (-DDC=). On the 5.9 branch the project ini
# (Config/DefaultEngine.ini + Config/Linux/LinuxEngine.ini) already does this; the args are then redundant but harmless.
UT4_DDC_DIR=${UT4_DDC_DIR:-/mnt/ut4-ddc}
ut4_ddc_init() {
  local root=${1:-} minor
  UT4_DDC_DOCKER=(); UT4_DDC_UE=""; UT4_DDC_UAT=()
  [ "${UT4_DDC_DISABLE:-0}" = 1 ] && return 0
  # the marker proves the NFS/bind mount is live (an empty unmounted dir would silently fill the root disk)
  if ! timeout 20 test -f "$UT4_DDC_DIR/.ut4-ddc" 2>/dev/null; then
    echo "ut4-ddc: share not mounted at $UT4_DDC_DIR - using local DDC only" >&2; return 0
  fi
  minor=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["MinorVersion"])' "$root/Engine/Build/Build.version" 2>/dev/null || echo 8)
  local graph=Default
  [ "$minor" -ge 9 ] && graph='(ProjectPak,EnginePak,ZenLocal,ZenShared,Shared,Cloud)'   # 5.9 Default has no filesystem Shared
  UT4_DDC_DOCKER=(-v "$UT4_DDC_DIR:$UT4_DDC_DIR")
  UT4_DDC_UE="-DDC=$graph -SharedDataCachePath=$UT4_DDC_DIR"
  UT4_DDC_UAT=("-AdditionalCookerOptions=$UT4_DDC_UE")
  echo "ut4-ddc: using shared DDC $UT4_DDC_DIR (engine 5.$minor, graph $graph)" >&2
}
