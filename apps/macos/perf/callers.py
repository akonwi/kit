#!/usr/bin/env python3
"""callers.py TRACE PID NEEDLE [DEPTH]: the commonest call paths into NEEDLE on the main thread."""
import collections, subprocess, sys, xml.etree.ElementTree as ET
sys.path.insert(0, __import__("os").path.dirname(__file__))
trace, pid, needle = sys.argv[1], int(sys.argv[2]), sys.argv[3]
depth = int(sys.argv[4]) if len(sys.argv) > 4 else 14
out = subprocess.run(["xctrace", "export", "--input", trace, "--xpath",
                      '/trace-toc/run[@number="1"]/data/table[@schema="time-profile"]'], capture_output=True, text=True).stdout
root = ET.fromstring(out)
by_id = {}
def resolve(e):
    r = e.get("ref")
    if r is not None: return by_id[r]
    if e.get("id") is not None: by_id[e.get("id")] = e
    for c in e: resolve(c)
    return e
paths = collections.Counter()
interesting = collections.Counter()
total = 0
for row in root.iter("row"):
    cells = {c.tag: c for c in (resolve(c) for c in row)}
    th, st, w = cells.get("thread"), cells.get("tagged-backtrace"), cells.get("weight")
    if th is None or st is None or "Main Thread" not in (th.get("fmt") or "") or f"pid: {pid}" not in th.get("fmt"):
        continue
    frames = [(by_id[f.get("ref")] if f.get("ref") else f).get("name") or "?" for f in st.iter("frame")]
    idx = next((i for i, f in enumerate(frames) if needle in f), None)
    if idx is None: continue
    ms = int(w.text) / 1e6
    total += ms
    above = [f.split(" (in ")[0][:110] for f in frames[idx + 1: idx + 1 + depth]]
    paths[" <- ".join(above[:6])] += ms
    for f in set(frames[idx + 1:]):
        interesting[f[:140]] += ms
print("total ms", total)
print("--- commonest immediate paths")
for p, v in paths.most_common(12): print(round(v), p)
print("--- inclusive callers (non-system-looking)")
for f, v in interesting.most_common(400):
    if any(k in f for k in ("Markdown", "Transcript", "Kit", "Tool", "Code", "Message", "List", "Baseline", "Row", "Gallery", "Annotation", "Inline", "Stack", "Text")):
        print(round(v), f)
