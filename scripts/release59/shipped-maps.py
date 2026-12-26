#!/usr/bin/env python3
"""Shipped client map list for the dedicated-server vote / hub map filter.

The server only offers a map to clients (map vote, hub map list) if the shipped clients
can load it (AUTGameState::IsMapOfferedToClients in the game). The list lives in the
server's Engine.ini (NOT Game.ini: the engine deletes the saved Game.ini, see the hub's -nowrite):

    [/Script/UnrealTournament.UTGameState]
    ShippedClientMapsList=CTF-Face,DM-Chill,...

(one comma separated line; `+Array=` lines are not read from the saved ini, and a line also works as a -ini: override)

so it must come from the client packages and never be edited by hand.

  shipped-maps.py gen   <pak|list.txt> [...]    print the Game.ini block: maps present in EVERY given
                                                pak (give the Linux, Windows and Mac client paks)
  shipped-maps.py check <Game.ini|block> <pak|list.txt> [...]
                                                exit 1 if a configured map is missing from any pak
                                                (players would hit PackageMissing); maps in the paks
                                                but not in the list are only reported

  shipped-maps.py vote --server <pak|txt> --base <pak|txt> [--base ...] --assets A.json [--assets B.json ...]
                       [--exclude FILE] [--min-age-days N] [--switch ISO]
                                                the VOTE list = base-pak maps (in every --base) + maps that are
                                                in the server pak AND released as <Map>-<Plat>NoEditor.pak in EVERY
                                                --assets release (gh release view maps-<plat>-v2 --json assets),
                                                older than N days (assets created before --switch <ISO time of the installers' 5.9 default flip> count as old), and not in FILE (one map per line, # comments:
                                                pulled maps, maps failing the bot check). Reasons go to stderr.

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
    for m in re.finditer(r'"([^"]+\.umap)"|^\s*(\S+\.umap)\s*$', text, re.M):
        p = m.group(1) or m.group(2)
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

def vote(a):
    import json, datetime
    server, base, assets, excl, minage, switch = None, [], [], set(), 0, None
    i = 0
    while i < len(a):
        k, v = a[i], a[i + 1] if i + 1 < len(a) else None
        if k == "--server": server = v
        elif k == "--base": base.append(v)
        elif k == "--assets": assets.append(v)
        elif k == "--exclude":
            excl = {l.split("#")[0].strip().lower() for l in open(v) if l.split("#")[0].strip()}
        elif k == "--min-age-days": minage = int(v)
        elif k == "--switch": switch = datetime.datetime.fromisoformat(v.replace("Z", "+00:00"))
        else: sys.exit(__doc__)
        i += 2
    if not server or not base or not assets:
        sys.exit(__doc__)
    now = datetime.datetime.now(datetime.timezone.utc)
    rel = []
    for f in assets:
        d = json.load(open(f, encoding="utf-8"))
        got = {}
        for x in d["assets"]:
            m = re.match(r"^(.+)-(?:Linux|Mac|Windows)NoEditor\.pak$", x["name"])
            if m:
                created = datetime.datetime.fromisoformat(x["createdAt"].replace("Z", "+00:00"))
                # every player who used the installer since the 5.9 switch has what was released before it
                age = 10**6 if (switch is not None and created <= switch) else (now - created).days
                got[m.group(1).lower()] = age
        rel.append(got)
    out = set.intersection(*[maps_in(b) for b in base])
    srv = maps_in(server)
    for n in sorted(srv, key=str.lower):
        if n in out:
            continue
        l = n.lower()
        why = None
        if l in excl: why = "excluded"
        elif any(l not in r for r in rel): why = "not released on all platforms"
        elif any(r[l] < minage for r in rel): why = "released less than %d days ago" % minage
        if why: print("; not offered: %s (%s)" % (n, why), file=sys.stderr)
        else: out.add(n)
    print("[/Script/UnrealTournament.UTGameState]")
    print("ShippedClientMapsList=" + ",".join(sorted(out, key=str.lower)))
    return 0

def main(a):
    if len(a) < 2 or a[0] not in ("gen", "check", "vote"):
        sys.exit(__doc__)
    if a[0] == "vote":
        return vote(a[1:])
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
