"""Compute the recursive /Game + /Engine package dependency closure of every map in maps-59.txt, with the editor's
AssetRegistry (hard + soft references). Output: <OUT>/<Map>-closure.txt, one package path per line.
build-all-paks-59.sh ships, per map, every closure package whose cooked files are NOT in the platform's base pak
(basepak-<plat>.txt), so a downloaded map pak is self-contained. Run inside the editor (see make-closures.sh).
Env: MAPS_FILE (default maps-59.txt next to this script)  CLOSURE_OUT (output dir)  CLOSURE_SECTIONS (default
"base downloads risky")  ONLY="Map1 Map2" (subset)."""
import os, unreal

HERE = os.path.dirname(os.path.abspath(__file__)) if "__file__" in globals() else os.getcwd()
LIST = os.environ.get("MAPS_FILE", os.path.join(HERE, "maps-59.txt"))
OUT = os.environ.get("CLOSURE_OUT", "/tmp/closure")
SECTIONS = os.environ.get("CLOSURE_SECTIONS", "base downloads risky").split()
ONLY = os.environ.get("ONLY", "").split()
SIBLING_ROOTS = ["/Engine/EngineSky"]
os.makedirs(OUT, exist_ok=True)

ar = unreal.AssetRegistryHelpers.get_asset_registry()
ar.wait_for_completion()
worlds = {}
for a in ar.get_assets_by_class(unreal.TopLevelAssetPath("/Script/Engine", "World")):
    pkg = str(a.package_name)
    if pkg.startswith("/Game/RecoveredMaps/") or pkg.startswith("/Game/58/"):
        continue          # converted/community maps are not stock; the stock maps live under RestrictedAssets/Maps
    worlds.setdefault(str(a.asset_name), []).append(pkg)

maps, sec = [], None
for line in open(LIST):
    line = line.strip()
    if not line or line.startswith("#"):
        continue
    if line.startswith("["):
        sec = line[1:-1]; continue
    if sec in SECTIONS:
        parts = line.split()
        maps.append((parts[0], parts[1] if len(parts) > 1 else None))

opts = unreal.AssetRegistryDependencyOptions(include_soft_package_references=True, include_hard_package_references=True)
n_ok = 0
for name, pkg in maps:
    if ONLY and name not in ONLY:
        continue
    if pkg is None:
        c = worlds.get(name, [])
        if len(c) != 1:
            unreal.log_error("CLOSURE: %s: %d candidates %s (give the full /Game path as 2nd column)" % (name, len(c), c)); continue
        pkg = c[0]
    seen, frontier = set(), [pkg]
    while frontier:
        cur = frontier.pop()
        if cur in seen:
            continue
        seen.add(cur)
        for d in (ar.get_dependencies(cur, opts) or []):
            d = str(d)
            if d.startswith(("/Game/", "/Engine/")) and d not in seen:
                frontier.append(d)
    # Directory-level additions: the registry misses references that live inside Blueprint defaults (e.g. BP_Sky_Sphere ->
    # C_Sky_*_Color curves are loaded at runtime but not reported). If a closure package lives under one of these roots,
    # ship everything under that root. Extend this list from check-map-paks.sh findings ("dependent package ... not available").
    for root in SIBLING_ROOTS:
        if any(p.startswith(root + "/") for p in seen):
            for ad in ar.get_assets_by_path(root, recursive=True):
                seen.add(str(ad.package_name))
    with open(os.path.join(OUT, name + "-closure.txt"), "w") as f:
        f.write("\n".join(sorted(seen)) + "\n")
    unreal.log("CLOSURE: %s %s -> %d packages" % (name, pkg, len(seen)))
    n_ok += 1
unreal.log("CLOSURE: done %d maps -> %s" % (n_ok, OUT))
