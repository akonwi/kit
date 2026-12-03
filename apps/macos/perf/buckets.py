"""buckets.py TRACE PID PASSES.json: main-thread time within the passes, by the innermost cause it falls under (selection overlays, text views, shaping, drawing, accessibility...)."""
import collections, datetime, json, subprocess, sys, xml.etree.ElementTree as ET
trace, pid, passes = sys.argv[1], int(sys.argv[2]), json.load(open(sys.argv[3]))
toc = ET.fromstring(subprocess.run(["xctrace","export","--input",trace,"--toc"],capture_output=True,text=True).stdout)
t0 = datetime.datetime.fromisoformat(toc.find(".//start-date").text).timestamp()
out = subprocess.run(["xctrace","export","--input",trace,"--xpath",'/trace-toc/run[@number="1"]/data/table[@schema="time-profile"]'],capture_output=True,text=True).stdout
root=ET.fromstring(out); by={}
def res(e):
    r=e.get("ref")
    if r is not None: return by[r]
    if e.get("id") is not None: by[e.get("id")]=e
    for c in e: res(c)
    return e
win=[(p["start"]-t0,p["end"]-t0) for p in passes]
B=[("selection overlay (SwiftUI textSelection)",("SelectionOverlay","SelectionTextField","AppKitTextSelection")),
   ("CodeTextView",("CodeTextView","CodeNSTextView")),("ProseText",("ProseText","ProseNSTextView","TranscriptTextView","MarkdownProse","ProseStyle")),("NSTextView (other)",("NSTextView","NSTextStorage","NSLayoutManager","NSTypesetter","NSATSTypesetter")),
   ("platform view host (other)",("AppKitPlatformViewHost","PlatformViewChild","PlatformViewRepresentable")),
   ("text shaping",("CTLine","CTTypesetter","TypesetterRun","StyledTextLayout","NSCoreTypesetter","CTFramesetter","TextLayoutManager","NSLayoutManager")),
   ("accessibility",("ccessibility",)),
   ("CA display (draw)",("CA::Layer::display_if_needed",)),
   ("CA commit (other)",("CA::Transaction::commit",)),
   ("XCTWaiter/sleep",("XCTWaiter",)),
  ]
tot=0; got=collections.Counter()
for row in root.iter("row"):
    c={x.tag:x for x in (res(x) for x in row)}
    th,st,w,t=c.get("thread"),c.get("tagged-backtrace"),c.get("weight"),c.get("sample-time")
    if th is None or st is None or "Main Thread" not in (th.get("fmt") or "") or f"pid: {pid}" not in th.get("fmt"): continue
    s=int(t.text)/1e9
    if not any(a<=s<=b for a,b in win): continue
    fr=[(by[f.get("ref")] if f.get("ref") else f).get("name") or "?" for f in st.iter("frame")]
    ms=int(w.text)/1e6; tot+=ms
    # leaf-most matching bucket owns the sample (innermost cause)
    owner="other (SwiftUI graph/layout, AppKit)"
    for f in fr:
        hit=next((n for n,ks in B if any(k in f for k in ks)),None)
        if hit: owner=hit; break
    got[owner]+=ms
print("total",round(tot))
for k,v in got.most_common(): print(round(v), f"{100*v/tot:.1f}%", k)
