#!/usr/bin/env python3
"""Turns the raw output of ut4view.sh / ut4view.ps1 into shots/, contact.png, index.json and report.html.

Screenshots are taken in viewpoint order (HighresScreenshot00000.png = viewpoint 0, ...), so they are matched to
viewpoints by sort order. Standard library only (uses analyze.py for PNG decoding and pixel heuristics).
"""
import argparse, base64, glob, json, os, re, shutil, sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import analyze  # noqa: E402


def contact_sheet(thumbs, cols=3, pad=6):
    """thumbs: list of PNG bytes (all the same size). Returns (w, h, png bytes)."""
    import tempfile
    imgs = []
    for t in thumbs:
        fd, p = tempfile.mkstemp(suffix=".png"); os.write(fd, t); os.close(fd)
        try:
            imgs.append(analyze.read_png(p))
        finally:
            os.remove(p)
    if not imgs:
        return 0, 0, b""
    tw, th = imgs[0][0], imgs[0][1]
    rows_n = (len(imgs) + cols - 1) // cols
    W, H = cols * tw + (cols + 1) * pad, rows_n * th + (rows_n + 1) * pad
    canvas = [bytearray(b"\x18\x1b\x20" * W) for _ in range(H)]
    for n, (w, h, ch, rows) in enumerate(imgs):
        ox, oy = pad + (n % cols) * (tw + pad), pad + (n // cols) * (th + pad)
        for y in range(min(h, th)):
            r = rows[y]
            if ch == 3:
                canvas[oy + y][ox * 3:(ox + min(w, tw)) * 3] = r[:min(w, tw) * 3]
            else:
                for x in range(min(w, tw)):
                    canvas[oy + y][(ox + x) * 3:(ox + x) * 3 + 3] = r[x * ch:x * ch + 3]
    return W, H, analyze.write_png(None, W, H, canvas)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--map", required=True)
    ap.add_argument("--dir", required=True)
    ap.add_argument("--viewpoints", required=True)
    ap.add_argument("--preview", default=None)
    ap.add_argument("--rc", type=int, default=0)
    ap.add_argument("--res", default="1920x1080")
    ap.add_argument("--platform", default="linux")
    a = ap.parse_args()

    vps = json.load(open(a.viewpoints))
    vps = vps.get("viewpoints", vps) if isinstance(vps, dict) else vps
    shots = sorted(glob.glob(os.path.join(a.dir, "saved", "Screenshots", "**", "*.png"), recursive=True))
    sdir = os.path.join(a.dir, "shots"); os.makedirs(sdir, exist_ok=True)

    logs = glob.glob(os.path.join(a.dir, "saved", "Logs", "*.log"))
    log = open(max(logs, key=os.path.getmtime), errors="replace").read() if logs else ""
    loaded = bool(re.search(r"LogLoad: Took [\d.]+ seconds to LoadMap\(.*%s" % re.escape(a.map), log, re.I))
    crashed = bool(re.search(r"Fatal error:|Assertion failed:|Caught signal|Critical error", log))
    teleports = len(re.findall(r"CsvExecCommand : BugItGo", log))

    # camera pose actually reached at shot time (ut4view.sh issues BugIt just before each shot)
    poses = [tuple(float(x) for x in m.groups()) for m in re.finditer(
        r"LogCheatManager: BugItGo (-?[\d.]+) (-?[\d.]+) (-?[\d.]+) (-?[\d.]+) (-?[\d.]+) (-?[\d.]+)\s*$", log, re.M)]
    entries, thumbs = [], []
    cfg = dict(analyze.DEFAULT_CFG)
    for i, v in enumerate(vps):
        name = re.sub(r"[^A-Za-z0-9_.-]+", "_", str(v.get("name", "vp%d" % i)))
        e = {"index": i, "name": v.get("name", name), "loc": v["loc"], "rot": v.get("rot", [0, 0, 0]), "file": None}
        if i < len(poses):
            q = poses[i]; e["actual"] = {"loc": list(q[:3]), "rot": list(q[3:])}
            dist = sum((a - b) ** 2 for a, b in zip(q[:3], v["loc"])) ** 0.5
            dyaw = abs(((q[4] - e["rot"][1] + 180) % 360) - 180)
            e["pose_error"] = {"loc_uu": round(dist, 1), "yaw_deg": round(dyaw, 1)}
            if dist > 100 or dyaw > 10:
                e.setdefault("pose_warn", True)
        if i < len(shots):
            dst = os.path.join(sdir, "%02d-%s.png" % (i, name))
            shutil.copyfile(shots[i], dst)
            e["file"] = "shots/" + os.path.basename(dst)
            try:
                m, thumb = analyze.analyze_image(dst, thumb_factor=4)
                probs, warns = analyze.image_verdict(m, cfg)
                e.update(metrics=m, problems=probs, warnings=list(e.get("warnings", [])) + warns, thumb_b64=base64.b64encode(thumb).decode())
                thumbs.append(thumb)
            except Exception as ex:  # noqa
                e.update(problems=["unreadable screenshot: %s" % ex], warnings=[])
        else:
            e["problems"] = ["no screenshot produced"]
        entries.append(e)

    sheet_file = None
    if thumbs:
        try:
            _, _, png = contact_sheet(thumbs)
            sheet_file = "contact.png"
            open(os.path.join(a.dir, sheet_file), "wb").write(png)
        except Exception as ex:  # noqa
            print("contact sheet failed: %s" % ex, file=sys.stderr)

    prev_file, prev_b64, prev_mime = None, None, None
    if a.preview and os.path.exists(a.preview):
        prev_file = "preview" + os.path.splitext(a.preview)[1].lower()
        shutil.copyfile(a.preview, os.path.join(a.dir, prev_file))
        prev_b64 = base64.b64encode(open(a.preview, "rb").read()).decode()
        prev_mime = "image/png" if prev_file.endswith(".png") else "image/jpeg"

    for e in entries:
        if e.get("pose_warn"):
            e.setdefault("warnings", []).append("camera ended %.0fuu / %.0fdeg from the requested pose" % (e["pose_error"]["loc_uu"], e["pose_error"]["yaw_deg"]))
    ok = loaded and not crashed and all(e.get("file") for e in entries)
    flagged = [e["name"] for e in entries if e.get("problems") or e.get("warnings")]
    verdict = "FAIL" if not ok else ("WARN" if flagged else "PASS")
    index = {"map": a.map, "platform": a.platform, "resolution": a.res, "verdict": verdict, "map_loaded": loaded,
             "crashed": crashed, "client_rc": a.rc, "teleports_logged": teleports, "preview": prev_file,
             "contact_sheet": sheet_file,
             "viewpoints": [{k: v for k, v in e.items() if k != "thumb_b64"} for e in entries]}
    json.dump(index, open(os.path.join(a.dir, "index.json"), "w"), indent=1)

    h = ["<!doctype html><html><head><meta charset='utf-8'><title>%s viewpoints</title><style>%s%s</style></head><body>" % (
        analyze.esc(a.map), analyze.CSS,
        ".pair{display:flex;gap:12px;flex-wrap:wrap;margin:10px 0}.pair img{max-width:100%}.col{flex:1 1 420px;min-width:300px}"
        ".col h4{margin:2px 0;color:#8c98a8;font-size:12px;font-weight:600}")]
    h.append("<header><h1>%s viewpoints <span class='v %s'>%s</span></h1><div class='sub'>%s &middot; %s &middot; map loaded: %s &middot; "
             "%d viewpoints, %d teleports logged</div></header><main>" % (
                 analyze.esc(a.map), verdict, verdict, a.platform, a.res, loaded, len(entries), teleports))
    if sheet_file:
        h.append("<p><a href='contact.png'>contact sheet</a> &middot; <a href='index.json'>index.json</a></p>")
    for e in entries:
        h.append("<section class='map'><h2>%d. %s</h2><div class='sub'>loc %s &middot; rot (pitch,yaw,roll) %s</div><div class='pair'>" % (
            e["index"] + 1, analyze.esc(e["name"]), e["loc"], e["rot"]))
        if prev_b64:
            h.append("<div class='col'><h4>original preview</h4><img src='data:%s;base64,%s'></div>" % (prev_mime, prev_b64))
        if e.get("thumb_b64"):
            m = e["metrics"]
            h.append("<div class='col'><h4>converted</h4><a href='%s'><img src='data:image/png;base64,%s'></a>"
                     "<div class='m'>luma %s/%s &middot; magenta %s%% &middot; <span class='%s'>%s</span></div></div>" % (
                         e["file"], e["thumb_b64"], m["mean_luma"], m["std_luma"], round(m["magenta_frac"] * 100, 2),
                         "bad" if e["problems"] else "ok", analyze.esc(", ".join(e["problems"] + e["warnings"]) or "looks normal")))
        else:
            h.append("<div class='col bad'>%s</div>" % analyze.esc("; ".join(e["problems"])))
        h.append("</div></section>")
    h.append("</main></body></html>")
    open(os.path.join(a.dir, "report.html"), "w").write("".join(h))
    print("%s: %s (%d/%d shots, map loaded=%s, crashed=%s)" % (a.map, verdict, sum(1 for e in entries if e.get("file")), len(entries), loaded, crashed))
    return 1 if verdict == "FAIL" else 0


if __name__ == "__main__":
    sys.exit(main())
