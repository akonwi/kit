"""steady.py TRACE PID PASSES.json [NEEDLE]: inclusive main-thread time per frame within the passes, from a Time Profiler trace; with NEEDLE, only samples under it."""
import collections, datetime, json, subprocess, sys, xml.etree.ElementTree as ET
trace, pid, passes = sys.argv[1], int(sys.argv[2]), json.load(open(sys.argv[3]))
flt = sys.argv[4] if len(sys.argv) > 4 else None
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
inc=collections.Counter(); self_=collections.Counter(); tot=0
for row in root.iter("row"):
    c={x.tag:x for x in (res(x) for x in row)}
    th,st,w,t=c.get("thread"),c.get("tagged-backtrace"),c.get("weight"),c.get("sample-time")
    if th is None or st is None or "Main Thread" not in (th.get("fmt") or "") or f"pid: {pid}" not in th.get("fmt"): continue
    s=int(t.text)/1e9
    if not any(a<=s<=b for a,b in win): continue
    fr=[(by[f.get("ref")] if f.get("ref") else f).get("name") or "?" for f in st.iter("frame")]
    if flt:
        i=next((i for i,f in enumerate(fr) if flt in f),None)
        if i is None: continue
        fr=fr[:i+1]
    ms=int(w.text)/1e6; tot+=ms
    for f in set(fr): inc[f[:130]]+=ms
    self_[fr[0][:100]]+=ms
print("total ms",round(tot))
skip=("AG::","partial apply","withUnsafe","StatefulRule","0x1","deduplicated","Attribute.","_dispatch","CFRunLoop","__CF","NSApplication","Runner","Test.","swift::","completeTask","RunLoop","main","start")
for k,v in inc.most_common(300):
    if not any(s in k for s in skip): print(round(v),k)
print("--- self")
for k,v in self_.most_common(25): print(round(v),k)
