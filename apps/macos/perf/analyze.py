#!/usr/bin/env python3
"""Summarises a transcript scroll trace (Animation Hitches + Time Profiler).

    perf/analyze.py TRACE --pid PID [--passes PASSES.json] [--top N]

For the app's process, overall and per scroll pass (PASSES.json lists
{"name", "start", "end"} in Unix seconds, as bench.py writes):
  - hitches (Animation Hitches): count, total, p95, max;
  - potential hangs on the main thread: count, total, max;
  - main-thread busy time from Time Profiler samples, split by the caller
    that caused it (the first matching frame from the root), and how much
    of it is text shaping/measurement.
"""
import argparse, collections, datetime, json, subprocess, sys, xml.etree.ElementTree as ET

# Callers, checked from the root of the stack down; the first match owns the sample.
CALLERS = [
    ("flushMeasurements (resize pass)", "NativeTranscriptCoordinator.flushMeasurements"),
    ("receive (history/updates)", "NativeTranscriptCoordinator.receive"),
    ("invalidateHeights", "NativeTranscriptCoordinator.invalidateHeights"),
    ("viewFor/configure (cell reuse)", "tableView(_:viewFor:row:)"),
    ("wheel monitor", "startWheelRouting"),
    ("scrollWheel", "NativeTranscriptScrollView.scrollWheel"),
    ("accessibility", "accessibility"),
    ("AX (other)", "AXUIElement"),
    ("display cycle (layout/display)", "NSDisplayCycleFlush"),
    ("CA commit observer", "CA::Transaction::flush_as_runloop_observer"),
    ("SwiftUI update", "AG::Graph::UpdateStack::update"),
    ("timers/dispatch main", "_dispatch_main_queue_callback_4CF"),
]

# Work kinds, anywhere on the stack.
KINDS = {
    "text shaping/measure": ["CTLineCreateWithAttributedString", "__NSStringDrawingEngine", "CTFramesetter", "CTTypesetter",
                              "NSTextLayoutManager", "NSLayoutManager", "TShapingEngine"],
    "markdown parse": ["MarkdownContent.init"],
    "markdown cache lookup": ["MarkdownContentCache.content"],
    "syntax highlight": ["Highlight"],
    "GeometryReader": ["GeometryReader"],
    "AnyView/rootView set": ["NSHostingView.rootView.setter", "AnyView"],
    "image decode": ["ImageIO", "CGImageSource"],
    "accessibility": ["ccessibility"],
}


def export(trace, schema):
    out = subprocess.run(["xctrace", "export", "--input", trace, "--xpath",
                          f'/trace-toc/run[@number="1"]/data/table[@schema="{schema}"]'],
                         capture_output=True, text=True).stdout
    return ET.fromstring(out) if out.strip() else None


def trace_start(trace):
    toc = subprocess.run(["xctrace", "export", "--input", trace, "--toc"], capture_output=True, text=True).stdout
    root = ET.fromstring(toc)
    text = root.find(".//start-date").text
    return datetime.datetime.fromisoformat(text).timestamp()


class Refs:
    def __init__(self):
        self.by_id = {}

    def resolve(self, element):
        ref = element.get("ref")
        if ref is not None:
            return self.by_id[ref]
        if element.get("id") is not None:
            self.by_id[element.get("id")] = element
        for child in element:
            self.resolve(child)
        return element


def table_rows(root):
    refs = Refs()
    if root is None:
        return
    for row in root.iter("row"):
        yield refs, [refs.resolve(c) for c in row]


def pctl(values, p):
    if not values:
        return 0
    values = sorted(values)
    return values[min(len(values) - 1, int(round((len(values) - 1) * p)))]


def pid_of(element):
    pid = element.find(".//pid")
    if pid is not None:
        return int(pid.text)
    # A thread whose process is a reference names its pid in its label.
    import re
    match = re.search(r"pid: (\d+)", element.get("fmt") or "")
    return int(match.group(1)) if match else None


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("trace")
    ap.add_argument("--pid", type=int, required=True)
    ap.add_argument("--passes")
    ap.add_argument("--top", type=int, default=0)
    args = ap.parse_args()
    t0 = trace_start(args.trace)
    windows = [{"name": "all", "start": 0, "end": 1e18}]
    if args.passes:
        for p in json.load(open(args.passes)):
            windows.append({"name": p["name"], "start": (p["start"] - t0) * 1e9, "end": (p["end"] - t0) * 1e9})

    def window_names(ns):
        return [w["name"] for w in windows if w["start"] <= ns < w["end"]]

    hitches = collections.defaultdict(list)
    for _, r in table_rows(export(args.trace, "hitches")):
        if pid_of(r[2]) != args.pid:
            continue
        for name in window_names(int(r[0].text)):
            hitches[name].append(int(r[1].text) / 1e6)
    hangs = collections.defaultdict(list)
    for _, r in table_rows(export(args.trace, "potential-hangs")):
        if pid_of(r[4]) != args.pid:
            continue
        for name in window_names(int(r[0].text)):
            hangs[name].append(int(r[1].text) / 1e6)

    busy = collections.Counter()
    callers = collections.defaultdict(collections.Counter)
    kinds = collections.defaultdict(collections.Counter)
    inclusive = collections.Counter()
    root = export(args.trace, "time-profile")
    refs = Refs()
    for row in (root.iter("row") if root is not None else []):
        cells = [refs.resolve(c) for c in row]
        by_tag = {c.tag: c for c in cells}
        thread, weight, stack, when = by_tag.get("thread"), by_tag.get("weight"), by_tag.get("tagged-backtrace"), by_tag.get("sample-time")
        if None in (thread, weight, stack, when) or "Main Thread" not in (thread.get("fmt") or "") or pid_of(thread) != args.pid:
            continue
        frames = [(refs.by_id[f.get("ref")] if f.get("ref") else f).get("name") or "" for f in stack.iter("frame")]
        if frames and ("mach_msg" in frames[0] or frames[0] in ("__psynch_cvwait", "kevent", "kevent_id")):
            continue
        ms = int(weight.text) / 1e6
        root_first = list(reversed(frames))
        caller = "other"
        for label, needle in CALLERS:
            if any(needle in f for f in root_first):
                caller = label
                break
        joined = "\n".join(frames)
        sample_kinds = [k for k, needles in KINDS.items() if any(n in joined for n in needles)]
        for name in window_names(int(when.text)):
            busy[name] += ms
            callers[name][caller] += ms
            for k in sample_kinds:
                kinds[name][k] += ms
        if args.top:
            for short in set(f.split(" (in ")[0] for f in frames):
                inclusive[short] += ms

    result = {}
    for w in windows:
        n = w["name"]
        h, g = hitches[n], hangs[n]
        result[n] = {
            "seconds": None if n == "all" else round((w["end"] - w["start"]) / 1e9, 2),
            "hitches": {"count": len(h), "total_ms": round(sum(h)), "p95_ms": round(pctl(h, .95), 1), "max_ms": round(max(h or [0]), 1)},
            "hangs": {"count": len(g), "total_ms": round(sum(g)), "max_ms": round(max(g or [0]), 1)},
            "main_busy_ms": round(busy[n]),
            "callers_ms": {k: round(v) for k, v in callers[n].most_common()},
            "kinds_ms": {k: round(v) for k, v in kinds[n].most_common()},
        }
    if args.top:
        result["top_inclusive_ms"] = [(k[:150], round(v)) for k, v in inclusive.most_common(args.top)]
    print(json.dumps(result, indent=1))


main()
