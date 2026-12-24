#!/usr/bin/env python3
"""Build baseline.json from a UE cook log: the set of assets that already produce errors/warnings at
cook time (so the same assets complaining at runtime are reported as 'known', not 'new')."""
import json, re, sys
log, out = sys.argv[1], sys.argv[2]
assets, errs = set(), 0
pat = re.compile(r"\[AssetLog\] \S*?([\w\-]+)\.(uasset|umap)")
for l in open(log, errors="replace"):
    if re.search(r"(LogBlueprint|LogMaterial|LogCoreRedirects|LogShaderCompilers): (Error|Warning)", l):
        m = pat.search(l)
        if m:
            assets.add(m.group(1))
        errs += 1
    m = re.search(r"Cooking a material resource \(in (\w+) hierarchy\)", l)
    if m:
        assets.add(m.group(1))
base = {
    "source": log.split("/")[-1], "cook_error_warning_lines": errs,
    "known_bad_assets": sorted(assets),
    "allow_patterns": [r"EMaxConcurrentResolutionRule", r"TimeDemoGameMode", r"UTTutorialGameMode", r"Example_Map",
                       r"datarouter\.ol\.epicgames\.com", r"SDL_OpenAudioDevice failed",
                       r"Could not resolve host", r"LogHttp:", r"PORTFIX",
                       # team skins/cosmetics are permanently gone (only redirector stubs remain; see DefaultGame.ini):
                       r"/Game/EpicInternal/(Teams|Cosmetic_Items)/", r"FemaleNecrisCharacter", r"SkaarjiCharacterContent"],
    "thresholds": {},
}
json.dump(base, open(out, "w"), indent=1)
print("baseline: %d known assets, %d cook error/warning lines" % (len(assets), errs))
