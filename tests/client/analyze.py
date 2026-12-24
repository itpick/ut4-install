#!/usr/bin/env python3
"""ut4 client test analyzer: turns per-map run dirs into verdicts, summary.json and report.html.

Pure standard library (no PIL/numpy needed) so it runs on a bare node or the Windows VM.
Per-map layout (written by ut4test.sh / ut4test.ps1):
    <run>/<Map>/run.json          launcher metadata (rc, wall time, cmdline, ...)
    <run>/<Map>/stdout.log        process stdout/stderr
    <run>/<Map>/saved/Logs/*.log  engine log
    <run>/<Map>/saved/Screenshots/**.png
    <run>/<Map>/saved/Profiling/CSV/*.csv   (csv profiler: frame times)
"""
import argparse, base64, csv, glob, html, json, os, re, struct, sys, zlib
csv.field_size_limit(1 << 30)

# ----------------------------------------------------------------------------- PNG
def read_png(path):
    """Decode 8-bit PNG -> (w, h, channels, bytearray rows). Tiny pure-python decoder."""
    try:  # fast path if Pillow happens to exist
        from PIL import Image
        im = Image.open(path).convert("RGB")
        w, h = im.size
        return w, h, 3, [im.tobytes()[y * w * 3:(y + 1) * w * 3] for y in range(h)]
    except ImportError:
        pass
    d = open(path, "rb").read()
    assert d[:8] == b"\x89PNG\r\n\x1a\n", "not a PNG"
    pos, idat, plte = 8, [], None
    while pos < len(d):
        ln, typ = struct.unpack(">I4s", d[pos:pos + 8])
        body = d[pos + 8:pos + 8 + ln]
        pos += 12 + ln
        if typ == b"IHDR":
            w, h, bd, ct, _, _, il = struct.unpack(">IIBBBBB", body)
        elif typ == b"PLTE":
            plte = body
        elif typ == b"IDAT":
            idat.append(body)
        elif typ == b"IEND":
            break
    if bd != 8 or il != 0:
        raise ValueError("unsupported PNG (bitdepth=%d interlace=%d)" % (bd, il))
    ch = {0: 1, 2: 3, 3: 1, 4: 2, 6: 4}[ct]
    raw = zlib.decompress(b"".join(idat))
    stride = w * ch
    rows, prev = [], bytearray(stride)
    p = 0
    for _ in range(h):
        f = raw[p]; line = bytearray(raw[p + 1:p + 1 + stride]); p += 1 + stride
        if f == 1:
            for i in range(ch, stride):
                line[i] = (line[i] + line[i - ch]) & 255
        elif f == 2:
            line = bytearray((a + b) & 255 for a, b in zip(line, prev))
        elif f == 3:
            for i in range(stride):
                l = line[i - ch] if i >= ch else 0
                line[i] = (line[i] + ((l + prev[i]) >> 1)) & 255
        elif f == 4:
            for i in range(stride):
                a = line[i - ch] if i >= ch else 0
                b = prev[i]; c = prev[i - ch] if i >= ch else 0
                pa, pb, pc = abs(b - c), abs(a - c), abs(a + b - 2 * c)
                pr = a if (pa <= pb and pa <= pc) else (b if pb <= pc else c)
                line[i] = (line[i] + pr) & 255
        rows.append(line); prev = line
    if ct == 3:  # palette -> RGB
        out = []
        for r in rows:
            o = bytearray()
            for i in r:
                o += plte[i * 3:i * 3 + 3]
            out.append(o)
        return w, h, 3, out
    return w, h, ch, rows


def write_png(path_or_none, w, h, rgb_rows):
    raw = b"".join(b"\x00" + bytes(r) for r in rgb_rows)
    def chunk(t, b):
        c = struct.pack(">I", len(b)) + t + b
        return c + struct.pack(">I", zlib.crc32(t + b) & 0xffffffff)
    png = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0)) \
        + chunk(b"IDAT", zlib.compress(raw, 6)) + chunk(b"IEND", b"")
    if path_or_none:
        open(path_or_none, "wb").write(png)
    return png


def analyze_image(path, thumb_factor=4):
    """Render-sanity heuristics on a screenshot. Returns metrics dict + thumbnail PNG bytes."""
    w, h, ch, rows = read_png(path)
    S = 3  # sample stride for statistics
    n = n_dark = n_mag = n_grey = 0
    sl = sl2 = 0.0
    hist = [0] * 16
    for y in range(0, h, S):
        r = rows[y]
        for x in range(0, w, S):
            i = x * ch
            if ch >= 3:
                R, G, B = r[i], r[i + 1], r[i + 2]
            else:
                R = G = B = r[i]
            lum = 0.2126 * R + 0.7152 * G + 0.0722 * B
            n += 1; sl += lum; sl2 += lum * lum
            hist[int(lum) >> 4] += 1
            if lum < 8:
                n_dark += 1
            if R > 190 and B > 190 and G < 90:      # default-material / missing-shader magenta
                n_mag += 1
            if max(R, G, B) - min(R, G, B) < 12:
                n_grey += 1
    mean = sl / n
    std = max(0.0, sl2 / n - mean * mean) ** 0.5
    top2 = sum(sorted(hist, reverse=True)[:2]) / n
    # checkerboard / WorldGridMaterial: near-grey frame dominated by two luminance levels with
    # a strong +-1-tile alternating pattern. Real scenes are coloured and have wide histograms.
    grey_frac = n_grey / n
    alt = 0; alt_n = 0
    for y in range(0, h, 7):
        r = rows[y]
        prev = None
        for x in range(0, w - 1, 2):
            i = x * ch
            lum = r[i] if ch < 3 else (r[i] + r[i + 1] + r[i + 2]) / 3
            if prev is not None:
                alt_n += 1
                if abs(lum - prev) > 6:
                    alt += 1
            prev = lum
    edge_frac = alt / max(1, alt_n)
    checker = grey_frac > 0.9 and top2 > 0.75 and 0.01 < edge_frac < 0.30
    # thumbnail: box-average by thumb_factor
    tw, th = w // thumb_factor, h // thumb_factor
    t = []
    f = thumb_factor
    for ty in range(th):
        o = bytearray()
        for tx in range(tw):
            sr = sg = sb = 0
            for dy in (0, f - 1):
                rr = rows[ty * f + dy]
                for dx in (0, f - 1):
                    i = (tx * f + dx) * ch
                    if ch >= 3:
                        sr += rr[i]; sg += rr[i + 1]; sb += rr[i + 2]
                    else:
                        sr += rr[i]; sg += rr[i]; sb += rr[i]
            o += bytes((sr // 4, sg // 4, sb // 4))
        t.append(o)
    return {
        "width": w, "height": h, "mean_luma": round(mean, 1), "std_luma": round(std, 1),
        "dark_frac": round(n_dark / n, 3), "magenta_frac": round(n_mag / n, 4),
        "grey_frac": round(grey_frac, 3), "top2_level_frac": round(top2, 3),
        "checker": bool(checker),
    }, write_png(None, tw, th, t)


def image_verdict(m, cfg):
    problems, warns = [], []
    if m["mean_luma"] < cfg["min_mean_luma"] or m["dark_frac"] > cfg["max_dark_frac"]:
        problems.append("mostly black (mean luma %.1f, %.0f%% near-black)" % (m["mean_luma"], m["dark_frac"] * 100))
    if m["checker"]:
        problems.append("looks like engine checkerboard/WorldGrid (grey %.0f%%, 2-level %.0f%%)" % (m["grey_frac"] * 100, m["top2_level_frac"] * 100))
    if m["magenta_frac"] > cfg["max_magenta_frac"]:
        problems.append("magenta default-material pixels %.2f%%" % (m["magenta_frac"] * 100))
    elif m["magenta_frac"] > cfg["warn_magenta_frac"]:
        warns.append("some magenta pixels %.2f%%" % (m["magenta_frac"] * 100))
    if m["std_luma"] < cfg["min_std_luma"]:
        problems.append("no image variance (std luma %.1f)" % m["std_luma"])
    return problems, warns

# ----------------------------------------------------------------------------- logs
CRASH_RE = re.compile(r"Fatal error:|Assertion failed:|Unhandled Exception|Caught signal|=== Critical error|"
                      r"appError called|SIGSEGV|Segmentation fault|VK_ERROR_DEVICE_LOST|DXGI_ERROR_DEVICE_(REMOVED|HUNG)|"
                      r"GPU crash|Exception code: 0x|EXCEPTION_ACCESS_VIOLATION|LogWindows: Error: appError|"
                      r"Signal \d+ caught")
ENSURE_RE = re.compile(r"Ensure condition failed:")
MAT_RE = re.compile(r"LogMaterial: (Warning|Error)")
MISSING_RE = re.compile(r"SkipPackage: .*does not exist|Failed to find object|Can't find file|Couldn't find package|"
                        r"Failed to load '|Missing (asset|package)|LoadErrors|Package .* does not exist")
IMPORT_RE = re.compile(r"Failed import|Failed to import|ImportText.*Failed|Failed to load /|Failed to resolve")
SHADER_RE = re.compile(r"LogShaders: (Warning|Error)|LogRenderer: (Warning|Error): .*(shader|material)|ShaderMap|missing shader", re.I)
LOADMAP_RE = re.compile(r"LogLoad: Took ([\d.]+) seconds to LoadMap\((.*?)\)")
LOADFAIL_RE = re.compile(r"Failed to load map|LoadMap failed|Failed to enter|Browse failed|Travel failed|Failed to load package '/Game/.*/Maps")
OBJLIST_RE = re.compile(r"Obj List: class=(\w+)")
OBJCNT_RE = re.compile(r"\] ?(\d+) Objects \(Total")
ASSET_RE = re.compile(r"(/Game/[\w/.\-]+|[\w\-]+\.uasset)")


def scan_log(path, map_name, baseline):
    r = {"log": os.path.basename(path) if path else None}
    if not path or not os.path.exists(path):
        r.update(started=False, loaded=False)
        return r
    lines = open(path, "r", errors="replace").read().splitlines()
    allow = [re.compile(p) for p in baseline.get("allow_patterns", [])]
    known = set(baseline.get("known_bad_assets", []))
    r["lines"] = len(lines)
    r["started"] = any("LogInit: Command Line" in l or "LogInit: Build:" in l for l in lines)
    loads = [(float(m.group(1)), m.group(2)) for l in lines for m in [LOADMAP_RE.search(l)] if m]
    r["loadmap"] = [{"secs": s, "map": m} for s, m in loads]
    r["loaded"] = any(map_name.lower() in m.lower() for _, m in loads)
    r["load_fail"] = [l.strip()[:240] for l in lines if LOADFAIL_RE.search(l)][:5]
    r["gpu_fail"] = [l.strip()[:240] for l in lines if "device could not be created" in l or "D3D11-compatible GPU" in l
                     or "Failed to create the Vulkan" in l or "No D3D12 adapter" in l][:3]
    crash = [l for l in lines if CRASH_RE.search(l) and "ommand Line:" not in l and "ommandline=" not in l]
    r["crash_lines"] = [c.strip()[:300] for c in crash][:12]
    ens = [l for l in lines if ENSURE_RE.search(l)]
    r["ensure_count"] = len(ens)
    r["ensure_lines"] = [e.strip()[:300] for e in ens][:8]
    r["clean_exit"] = any("LogExit: Exiting." in l for l in lines)
    r["match_in_progress_hint"] = any("LogGameState" in l and "InProgress" in l for l in lines)
    cats = {"material": MAT_RE, "missing_asset": MISSING_RE, "failed_import": IMPORT_RE, "shader": SHADER_RE}
    for name, rx in cats.items():
        hits = [l for l in lines if rx.search(l)]
        new, kn = [], 0
        for l in hits:
            if any(a.search(l) for a in allow):
                kn += 1; continue
            assets = set(m.group(1).split("/")[-1].split(".")[0] for m in ASSET_RE.finditer(l))
            if assets & known:
                kn += 1; continue
            new.append(l.strip())
        r[name] = {"total": len(hits), "known": kn, "new": len(new), "examples": [re.sub(r"^\[[^\]]*\]\[[^\]]*\]", "", n)[:260] for n in new[:6]]}
    # materials that silently fell back to the engine default (WorldGridMaterial checkerboard) because their shader map is bad/missing
    dm = set()
    for l in lines:
        m = re.search(r"Invalid shader map ID caching shaders for '([^']+)', will use default material", l)
        if m:
            dm.add(m.group(1))
    r["default_material_fallbacks"] = sorted(dm)
    # blueprint script warning floods (e.g. switch with no matching case on tick)
    sw = {}
    for i, l in enumerate(lines):
        if "LogScript: Warning:" in l and "Script call stack" not in l:
            key = re.sub(r"^\[[^\]]*\]\[[^\]]*\]", "", l).strip()[:110]
            fn = ""
            for j in range(i + 1, min(i + 4, len(lines))):
                if lines[j].lstrip().startswith("Function "):
                    fn = lines[j].strip().split(" ")[1].split(":")[0][-80:]
                    break
            sw[(key, fn)] = sw.get((key, fn), 0) + 1
    r["script_warnings"] = [{"msg": k[0], "function": k[1], "count": c} for k, c in sorted(sw.items(), key=lambda x: -x[1])[:6]]
    r["script_warning_total"] = sum(sw.values())
    # distinct missing packages (useful for triage)
    pk = {}
    for l in lines:
        m = re.search(r"SkipPackage: (/\S+)", l)
        if m:
            pk[m.group(1)] = pk.get(m.group(1), 0) + 1
    r["missing_packages"] = sorted(pk)[:60]
    r["missing_package_count"] = len(pk)
    # object counts from 'obj list class=X'
    counts = {}
    cur = None
    for l in lines:
        m = OBJLIST_RE.search(l)
        if m:
            cur = m.group(1)
            continue
        m = OBJCNT_RE.search(l)
        if m and cur:
            counts[cur] = int(m.group(1)); cur = None
    r["obj_counts"] = counts
    return r


def frame_stats(csv_path):
    if not csv_path or not os.path.exists(csv_path):
        return None
    try:
        rd = csv.reader(open(csv_path, "r", errors="replace"))
        hdr = next(rd)
        cols = {k: hdr.index(k) for k in ("FrameTime", "GameThreadTime", "RenderThreadTime", "GPUTime") if k in hdr}
        vals = {k: [] for k in cols}
        for row in rd:
            for k, i in cols.items():
                try:
                    vals[k].append(float(row[i]))
                except (ValueError, IndexError):
                    pass
    except Exception as e:  # noqa
        return {"error": str(e)}
    out = {}
    for k, v in vals.items():
        if not v:
            continue
        v2 = sorted(v[len(v) // 4:])   # skip first quarter (load / PSO warm-up)
        if not v2:
            v2 = sorted(v)
        out[k] = {"mean": round(sum(v2) / len(v2), 2), "p95": round(v2[int(len(v2) * .95) - 1], 2),
                  "p99": round(v2[max(0, int(len(v2) * .99) - 1)], 2), "max": round(v2[-1], 2), "n": len(v)}
    if "FrameTime" in out and out["FrameTime"]["mean"] > 0:
        out["avg_fps"] = round(1000.0 / out["FrameTime"]["mean"], 1)
    return out

# ----------------------------------------------------------------------------- verdicts
DEFAULT_CFG = {"min_mean_luma": 18, "max_dark_frac": 0.85, "max_magenta_frac": 0.02, "warn_magenta_frac": 0.002,
               "min_std_luma": 8, "ensure_fail": 10, "min_good_shots": 2,
               "new_material_warn": 10, "new_missing_warn": 40, "new_import_warn": 5, "min_fps_warn": 5, "script_warn_max": 100}


def evaluate(mdir, mapname, baseline, cfg):
    meta = json.load(open(os.path.join(mdir, "run.json"))) if os.path.exists(os.path.join(mdir, "run.json")) else {}
    logs = glob.glob(os.path.join(mdir, "saved", "Logs", "*.log"))
    logs = [l for l in logs if "backup" not in os.path.basename(l).lower()] or logs
    logp = max(logs, key=os.path.getmtime) if logs else None
    L = scan_log(logp, mapname, baseline)
    # stdout (native crash dumps / signal handler output land here)
    so = os.path.join(mdir, "stdout.log")
    stdout_crash = []
    if os.path.exists(so):
        for l in open(so, errors="replace"):
            if CRASH_RE.search(l):
                stdout_crash.append(l.strip()[:300])
    shots = sorted(glob.glob(os.path.join(mdir, "saved", "Screenshots", "**", "*.png"), recursive=True))
    # a crash minidump on windows / crash folder on linux
    crashdirs = glob.glob(os.path.join(mdir, "saved", "Crashes", "*"))
    imgs = []
    icfg = dict(cfg)
    if not meta.get("expect_bots", True):   # menu map: dark flat background is legitimate (UI is Slate, not in HighResShot)
        icfg.update(min_mean_luma=0, max_dark_frac=1.01, min_std_luma=0)
    for p in shots:
        try:
            m, thumb = analyze_image(p)
            probs, warns = image_verdict(m, icfg)
            imgs.append({"file": os.path.relpath(p, mdir), "metrics": m, "problems": probs, "warnings": warns,
                         "thumb_b64": base64.b64encode(thumb).decode()})
        except Exception as e:  # noqa
            imgs.append({"file": os.path.relpath(p, mdir), "error": str(e), "problems": ["unreadable screenshot: %s" % e], "warnings": []})
    csvs = glob.glob(os.path.join(mdir, "saved", "Profiling", "CSV", "*.csv"))
    fs = frame_stats(csvs[0]) if csvs else None

    checks, fails, warns = [], [], []
    def chk(name, ok, detail="", level="fail", always=False):
        checks.append({"name": name, "ok": bool(ok), "detail": detail if (always or not ok) else "", "level": level})
        if not ok:
            (fails if level == "fail" else warns).append("%s: %s" % (name, detail))

    chk("client starts", L.get("started"), "; ".join(L.get("gpu_fail", [])) or "no engine start line in log")
    chk("map loads", L.get("loaded") and not L.get("load_fail"), "; ".join(L.get("load_fail", [])) or "no LoadMap line for %s" % mapname)
    crashed = bool(L.get("crash_lines") or stdout_crash or crashdirs)
    chk("no crash / assert", not crashed, "; ".join((L.get("crash_lines") or stdout_crash or ["crash dir present"])[:3]))
    chk("no ensure flood", L.get("ensure_count", 0) < cfg["ensure_fail"], "%d ensures" % L.get("ensure_count", 0), always=True)
    if L.get("ensure_count", 0) and L.get("ensure_count", 0) < cfg["ensure_fail"]:
        warns.append("ensures: %d (%s)" % (L["ensure_count"], L["ensure_lines"][0][:120]))
    chk("clean exit", L.get("clean_exit") and meta.get("rc", 0) in (0, None), "rc=%s clean_exit=%s" % (meta.get("rc"), L.get("clean_exit")), always=True)
    good = [i for i in imgs if not i.get("problems")]
    expect_shots = len(meta.get("shots_at", [1, 2, 3]))
    chk("screenshots taken", len(imgs) >= 1, "%d of %d" % (len(imgs), expect_shots), always=True)
    if len(imgs) < expect_shots:
        warns.append("only %d/%d screenshots" % (len(imgs), expect_shots))
    for i in imgs:
        for p in i.get("problems", []):
            pass
    bad = [i for i in imgs if i.get("problems")]
    chk("screenshots render normally", imgs and len(good) >= min(cfg["min_good_shots"], len(imgs)),
        "; ".join("%s: %s" % (os.path.basename(i["file"]), ", ".join(i["problems"])) for i in bad) or "no screenshots")
    if bad and good:
        warns.append("%d/%d screenshots flagged" % (len(bad), len(imgs)))
    for i in imgs:
        for w in i.get("warnings", []):
            warns.append("%s: %s" % (os.path.basename(i["file"]), w))
    needs_bots = meta.get("expect_bots", True)
    nb = L.get("obj_counts", {}).get("UTBot")
    if nb is None:
        nb = L.get("obj_counts", {}).get("UTBotPlayer")
    if needs_bots:
        chk("bots spawned", (nb or 0) >= 1, "UTBot object count=%s" % nb, always=True)
    for cat, label, key in (("material", "LogMaterial warnings/errors", "new_material_warn"),
                            ("missing_asset", "missing package/asset lines", "new_missing_warn"),
                            ("failed_import", "failed import lines", "new_import_warn")):
        c = L.get(cat, {"new": 0, "total": 0, "known": 0})
        chk(label + " vs baseline", c["new"] <= cfg[key], "%d new (%d total, %d known/cook-baseline)" % (c["new"], c["total"], c["known"]), "warn", always=True)
    dmf = L.get("default_material_fallbacks", [])
    chk("no default-material fallbacks", not dmf, "%d materials render as engine default (checkerboard): %s" % (len(dmf), ", ".join(dmf[:8])), "warn")
    stot = L.get("script_warning_total", 0)
    chk("no blueprint script warning flood", stot < cfg["script_warn_max"],
        "%d LogScript warnings; top: %s" % (stot, "; ".join("%s x%d in %s" % (w["msg"].replace("LogScript: Warning: ", "")[:80], w["count"], w["function"]) for w in L.get("script_warnings", [])[:2])), "warn")
    if fs and fs.get("avg_fps") is not None:
        chk("frame times present", True, "avg %.1f fps, p99 frame %.1f ms" % (fs["avg_fps"], fs["FrameTime"]["p99"]), always=True)
        chk("frame rate usable", fs["avg_fps"] >= cfg["min_fps_warn"], "avg %.1f fps" % fs["avg_fps"], "warn", always=True)
    else:
        chk("frame times present", False, "no csv profile", "warn")
    verdict = "FAIL" if fails else ("WARN" if warns else "PASS")
    return {"map": mapname, "mode": meta.get("mode"), "platform": meta.get("platform"), "verdict": verdict, "fails": fails,
            "warnings": warns, "checks": checks, "meta": meta, "log": L, "frame_stats": fs, "images": imgs,
            "stdout_crash": stdout_crash[:5]}

# ----------------------------------------------------------------------------- report
CSS = """body{font:14px/1.45 system-ui,sans-serif;margin:0;background:#12151a;color:#dde3ea}
header{padding:18px 24px;background:#1b2028;border-bottom:1px solid #2b3340}
h1{margin:0 0 4px;font-size:20px}.sub{color:#8c98a8;font-size:12px}
main{padding:16px 24px;max-width:1280px;margin:auto}
table{border-collapse:collapse;width:100%;margin:10px 0}th,td{padding:6px 10px;border-bottom:1px solid #2b3340;text-align:left;vertical-align:top}
th{color:#8c98a8;font-weight:600;font-size:12px}
.v{display:inline-block;padding:1px 9px;border-radius:10px;font-weight:700;font-size:12px}
.PASS{background:#1d5a33;color:#b9f5cf}.WARN{background:#6b5412;color:#ffe9a6}.FAIL{background:#6b1d1d;color:#ffc4c4}
section.map{background:#1b2028;border:1px solid #2b3340;border-radius:8px;margin:18px 0;padding:14px 18px}
section.map h2{margin:0 0 6px;font-size:17px}
.shots{display:flex;gap:10px;flex-wrap:wrap;margin:10px 0}.shot{width:320px}.shot img{width:320px;height:180px;border:1px solid #2b3340;display:block;image-rendering:auto}
.shot .m{font-size:11px;color:#8c98a8}.bad{color:#ff9a9a}.ok{color:#8fe3ae}.w{color:#f0cf6b}
pre{background:#0d1014;padding:8px;border-radius:6px;overflow:auto;font-size:11.5px;max-height:220px;white-space:pre-wrap;word-break:break-word}
details summary{cursor:pointer;color:#8c98a8;margin:6px 0}"""


def esc(s):
    return html.escape(str(s))


def render_report(summary, outdir):
    rows = []
    for r in summary["maps"]:
        fs = r.get("frame_stats") or {}
        rows.append("<tr><td><a href='#%s'>%s</a></td><td>%s</td><td><span class='v %s'>%s</span></td><td>%s</td><td>%s</td></tr>" % (
            esc(r["map"]), esc(r["map"]), esc(r.get("mode") or ""), r["verdict"], r["verdict"],
            esc(fs.get("avg_fps", "-")), esc("; ".join(r["fails"] + r["warnings"])[:200] or "-")))
    parts = ["<!doctype html><html><head><meta charset='utf-8'><title>UT4 client test %s</title><style>%s</style></head><body>" % (esc(summary["run_id"]), CSS),
             "<header><h1>UT4 client test &mdash; %s <span class='v %s'>%s</span></h1><div class='sub'>run %s &middot; %s &middot; client %s &middot; %s</div></header><main>" % (
                 esc(summary["platform"]), summary["verdict"], summary["verdict"], esc(summary["run_id"]), esc(summary["when"]),
                 esc(summary.get("client", "")), esc(summary.get("host", "")))]
    parts.append("<table><tr><th>Map</th><th>Mode</th><th>Verdict</th><th>Avg FPS</th><th>Issues</th></tr>%s</table>" % "".join(rows))
    for r in summary["maps"]:
        L = r["log"]
        parts.append("<section class='map' id='%s'><h2>%s <span class='v %s'>%s</span></h2>" % (esc(r["map"]), esc(r["map"]), r["verdict"], r["verdict"]))
        parts.append("<table><tr><th>Check</th><th>Result</th><th>Detail</th></tr>")
        for c in r["checks"]:
            cls = "ok" if c["ok"] else ("bad" if c["level"] == "fail" else "w")
            parts.append("<tr><td>%s</td><td class='%s'>%s</td><td>%s</td></tr>" % (esc(c["name"]), cls, "ok" if c["ok"] else c["level"].upper(), esc(c["detail"])))
        parts.append("</table><div class='shots'>")
        for i in r["images"]:
            m = i.get("metrics", {})
            link = esc(os.path.join(r["map"], i["file"]).replace("\\", "/"))
            if "thumb_b64" in i:
                parts.append("<div class='shot'><a href='%s'><img src='data:image/png;base64,%s'></a><div class='m'>%s &middot; luma %s/%s &middot; magenta %s%%<br><span class='%s'>%s</span></div></div>" % (
                    link, i["thumb_b64"], esc(os.path.basename(i["file"])), m.get("mean_luma"), m.get("std_luma"), round(m.get("magenta_frac", 0) * 100, 2),
                    "bad" if i["problems"] else "ok", esc(", ".join(i["problems"]) or "looks normal")))
            else:
                parts.append("<div class='shot bad'>%s: %s</div>" % (esc(i["file"]), esc(i.get("error"))))
        parts.append("</div>")
        fs = r.get("frame_stats")
        if fs and "FrameTime" in fs:
            parts.append("<div class='sub'>frame time ms (mean/p95/p99/max, after warm-up): " + " &middot; ".join(
                "%s %s/%s/%s/%s" % (k, v["mean"], v["p95"], v["p99"], v["max"]) for k, v in fs.items() if isinstance(v, dict)) + "</div>")
        parts.append("<div class='sub'>log: %s lines &middot; load %s &middot; objects %s &middot; missing packages %s &middot; ensures %s</div>" % (
            L.get("lines"), esc(", ".join("%.1fs" % x["secs"] for x in L.get("loadmap", [])) or "-"), esc(L.get("obj_counts")), L.get("missing_package_count"), L.get("ensure_count")))
        for cat in ("material", "missing_asset", "failed_import", "shader"):
            c = L.get(cat)
            if c and (c["new"] or c["total"]):
                parts.append("<details><summary>%s: %d new / %d known / %d total</summary><pre>%s</pre></details>" % (cat, c["new"], c["known"], c["total"], esc("\n".join(c["examples"]) or "(all known)")))
        if L.get("missing_packages"):
            parts.append("<details><summary>missing packages (%d distinct)</summary><pre>%s</pre></details>" % (L["missing_package_count"], esc("\n".join(L["missing_packages"]))))
        if L.get("crash_lines") or r.get("stdout_crash"):
            parts.append("<details open><summary>crash / assert lines</summary><pre>%s</pre></details>" % esc("\n".join((L.get("crash_lines") or []) + r.get("stdout_crash", []))))
        if r.get("meta", {}).get("cmdline"):
            parts.append("<details><summary>command line</summary><pre>%s</pre></details>" % esc(r["meta"]["cmdline"]))
        parts.append("</section>")
    parts.append("</main></body></html>")
    open(os.path.join(outdir, "report.html"), "w").write("".join(parts))

# ----------------------------------------------------------------------------- main
def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--run", required=True)
    ap.add_argument("--baseline", default=None)
    ap.add_argument("--platform", default="linux")
    ap.add_argument("--client", default="")
    ap.add_argument("--update-baseline", action="store_true")
    a = ap.parse_args()
    base = {}
    if a.baseline and os.path.exists(a.baseline):
        base = json.load(open(a.baseline))
    cfg = dict(DEFAULT_CFG); cfg.update(base.get("thresholds", {}))
    run = a.run.rstrip("/\\")
    maps = []
    for d in sorted(os.listdir(run)):
        if os.path.exists(os.path.join(run, d, "run.json")):
            maps.append(evaluate(os.path.join(run, d), d, base, cfg))
    verdict = "FAIL" if any(m["verdict"] == "FAIL" for m in maps) else ("WARN" if any(m["verdict"] == "WARN" for m in maps) else "PASS")
    import datetime, platform
    summary = {"run_id": os.path.basename(run), "platform": a.platform, "client": a.client, "host": platform.node(),
               "when": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%d %H:%M UTC"), "verdict": verdict,
               "counts": {v: sum(1 for m in maps if m["verdict"] == v) for v in ("PASS", "WARN", "FAIL")}, "maps": maps}
    # summary.json without bulky thumbnails
    slim = json.loads(json.dumps(summary))
    for m in slim["maps"]:
        for i in m["images"]:
            i.pop("thumb_b64", None)
    json.dump(slim, open(os.path.join(run, "summary.json"), "w"), indent=1)
    render_report(summary, run)
    for m in maps:
        print("%-5s %-22s %s" % (m["verdict"], m["map"], "; ".join(m["fails"] + m["warnings"])[:200]))
    print("OVERALL", verdict)
    return 1 if verdict == "FAIL" else 0


if __name__ == "__main__":
    sys.exit(main())
