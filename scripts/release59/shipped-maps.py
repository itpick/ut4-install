#!/usr/bin/env python3
"""Shipped client map list for the dedicated-server vote / hub map filter.

The server only offers a map to clients (map vote, hub map list) if the shipped clients
can load it (AUTGameState::IsMapOfferedToClients in the game). The list lives in the
server's Game.ini:

    [/Script/UnrealTournament.UTGameState]
    ShippedClientMapsList=CTF-Face,DM-Chill,...

(one comma separated line: the engine ignores `+Array=` lines in the saved Game.ini, and a
line also works as a -ini: override)

so it must come from the client packages and never be edited by hand.

  shipped-maps.py gen   <pak|list.txt> [...]    print the Game.ini block: maps present in EVERY given
                                                pak (give the Linux, Windows and Mac client paks)
  shipped-maps.py check <Game.ini|block> <pak|list.txt> [...]
                                                exit 1 if a configured map is missing from any pak
                                                (players would hit PackageMissing); maps in the paks
                                                but not in the list are only reported

A <pak> is read with UnrealPak -List (set UNREALPAK=/path/to/UnrealPak); a file ending in
.txt is taken as saved `UnrealPak -List` output. Run with python3 -I.
"""
import os, re, subprocess, sys

SKIP = {"entry", "ut-entry", "example_map"}      # menu / template levels, never a voteable map

def maps_in(src):
    if src.endswith(".txt"):
        text = open(src, errors="replace").read()
    else:
        up = os.environ.get("UNREALPAK")
        if not up:
            sys.exit("set UNREALPAK to the UnrealPak binary")
        text = subprocess.run([up, src, "-List"], capture_output=True, text=True, errors="replace").stdout
    out = set()
    for m in re.finditer(r'"([^"]+\.umap)"', text):
        p = m.group(1)
        if p.startswith("Engine/") or "/Engine/" in p:
            continue
        n = os.path.basename(p)[:-5]
        if n.lower() not in SKIP:
            out.add(n)
    if not out:
        sys.exit("no maps found in " + src)
    return out

def configured(path):
    m = re.search(r'^\s*ShippedClientMapsList\s*=\s*(\S+)', open(path).read(), re.M)
    return {x.strip() for x in m.group(1).split(",") if x.strip()} if m else set()

def main(a):
    if len(a) < 2 or a[0] not in ("gen", "check"):
        sys.exit(__doc__)
    if a[0] == "gen":
        sets = [maps_in(s) for s in a[1:]]
        common = set.intersection(*sets)
        for s, st in zip(a[1:], sets):
            print("; %s: %d maps, %d not in all paks" % (os.path.basename(s), len(st), len(st - common)), file=sys.stderr)
        print("[/Script/UnrealTournament.UTGameState]")
        print("ShippedClientMapsList=" + ",".join(sorted(common, key=str.lower)))
        return 0
    cfg = configured(a[1])
    if len(a) < 3 or not cfg:
        print("FAIL: need a Game.ini with ShippedClientMapsList and at least one pak"); return 1
    bad = 0
    for s in a[2:]:
        st = maps_in(s)
        low = {n.lower() for n in st}
        miss = sorted(n for n in cfg if n.lower() not in low)
        extra = sorted(n for n in st if n not in cfg)
        print("%s: %d configured, %d missing%s%s" % (os.path.basename(s), len(cfg), len(miss),
              (" -> " + ", ".join(miss)) if miss else "", ("; not in list (ok): " + ", ".join(extra)) if extra else ""))
        bad += len(miss)
    print("OK" if not bad else "FAIL: configured maps the clients cannot load")
    return 1 if bad else 0

sys.exit(main(sys.argv[1:]))
