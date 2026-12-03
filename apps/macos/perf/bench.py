#!/usr/bin/env python3
"""Transcript scroll benchmark for a channel-bound Kit Dev bundle.

    perf/bench.py --app dist/KitPerf.app --state perf/.out/windows.json [--label NAME]
        [--mode ax|wheel] [--xctrace TEMPLATE] [--runs N]

Launches the bundle on its own Kit home (passed explicitly as KIT_DEV_HOME,
which a channel-bound bundle reads in place of KIT_HOME), restores the
saved window, sizes it to 1200x900, waits for the transcript, then runs the
scroll passes (scrolldrive, by accessibility or the wheel) under Instruments,
recording load, CPU and footprint. Prints JSON
and appends it to perf/results.jsonl.

Hands off the Mac while it runs.
"""
import argparse, json, os, plistlib, re, shutil, subprocess, sys, time

HERE = os.path.dirname(os.path.abspath(__file__))
BIN = os.path.join(HERE, ".bin")

PASSES = [  # (name, direction, pt/s, seconds)
    ("up_3000", "up", 3000, 20),
    ("down_3000", "down", 3000, 15),
    ("up_12000", "up", 12000, 5),
    ("down_12000", "down", 12000, 5),
]


def load():
    return [float(x) for x in subprocess.run(["sysctl", "-n", "vm.loadavg"], capture_output=True, text=True).stdout.strip("{} \n").split()]


def footprint(pid):
    out = subprocess.run(["footprint", "-p", str(pid)], capture_output=True, text=True).stdout
    for line in out.splitlines():
        if "Footprint:" in line:
            value, unit = line.split("Footprint:")[1].split()[:2]
            return float(value) * {"KB": 1 / 1024, "MB": 1, "GB": 1024}[unit]
    return None


def cpu_seconds(pid):
    t = subprocess.run(["ps", "-o", "time=", "-p", str(pid)], capture_output=True, text=True).stdout.strip()
    parts = t.replace("-", ":").split(":")
    secs = 0.0
    for p in parts:
        secs = secs * 60 + float(p)
    return secs


def pids(executable):
    """The processes running exactly `executable`, compared literally."""
    out = subprocess.run(["ps", "-axo", "pid=,comm="], capture_output=True, text=True).stdout
    found = []
    for line in out.splitlines():
        pid, _, command = line.strip().partition(" ")
        if command.strip() == executable:
            found.append(int(pid))
    return found


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--app", required=True)
    ap.add_argument("--state", required=True)
    ap.add_argument("--label", default="")
    ap.add_argument("--mode", default="ax", choices=["ax", "wheel"])
    ap.add_argument("--no-trace", action="store_true")
    ap.add_argument("--dsym", default=os.path.join(HERE, "..", ".build/xcode/Build/Products/Release/Kit.dSYM"))
    ap.add_argument("--settle", type=float, default=8)
    ap.add_argument("--traced-passes", type=int, default=2, help="record only the first N passes")
    ap.add_argument("--defer-analysis", action="store_true", help="save the raw trace and passes; symbolicate and analyze later")
    args = ap.parse_args()
    # Labels name files under perf/; one plain file name component only.
    if args.label and not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]*", args.label):
        sys.exit("--label must be letters, digits, '.', '_' or '-'")

    bundle = os.path.realpath(args.app)
    info = plistlib.load(open(os.path.join(bundle, "Contents/Info.plist"), "rb"))
    home, ident = info.get("KitDevHome", ""), info["CFBundleIdentifier"]
    production = os.path.realpath(os.path.expanduser("~/.kit"))
    real = os.path.realpath(home) if home else ""
    if not re.fullmatch(r"com\.akonwi\.kit\.dev\.[A-Za-z0-9-]+", ident) or not real or real == production or real.startswith(production + os.sep):
        sys.exit("not an isolated channel-bound bundle")
    executable = os.path.join(bundle, "Contents/MacOS", info["CFBundleExecutable"])

    for pid in pids(executable):
        subprocess.run(["kill", str(pid)])
    time.sleep(1.5)
    saved = os.path.expanduser(f"~/Library/Application Support/{ident}/windows.json")
    os.makedirs(os.path.dirname(saved), exist_ok=True)
    shutil.copyfile(args.state, saved)

    result = {"app": bundle, "label": args.label, "mode": args.mode, "time": time.strftime("%Y-%m-%dT%H:%M:%S"),
              "load_before": load()}
    env = {k: v for k, v in os.environ.items() if k != "KIT_HOME"}
    subprocess.run(["open", "-n", "--env", f"KIT_DEV_HOME={real}", bundle], check=True, env=env)
    pid = None
    for _ in range(100):
        found = pids(executable)
        if found:
            pid = found[0]
            break
        time.sleep(0.1)
    assert pid, "app did not start"
    shown = subprocess.run(["ps", "-E", "-p", str(pid), "-o", "command="], capture_output=True, text=True).stdout.split()
    if f"KIT_DEV_HOME={real}" not in shown:
        subprocess.run(["kill", str(pid)])
        sys.exit("KitPerf is not on its own home; killed it")
    time.sleep(2)
    subprocess.run([os.path.join(BIN, "winctl"), str(pid), "100", "60", "1200", "900"], capture_output=True)
    time.sleep(args.settle)
    result["after_open"] = {"footprint_mb": footprint(pid)}

    trace = None
    stamp = f"{args.label or 'run'}-{time.strftime('%m%d-%H%M%S')}"
    if not args.no_trace:
        trace = os.path.join(HERE, "traces", stamp + ".trace")
        os.makedirs(os.path.dirname(trace), exist_ok=True)
        free = shutil.disk_usage(HERE).free / 1e9
        assert free > 20, f"only {free:.0f} GB free; not recording"
        # Time Profiler only, hard-capped: a slow build under AX scrolling
        # once grew an Animation Hitches recording to 72 GB.
        xc = subprocess.Popen(["xctrace", "record", "--template", "Time Profiler",
                               "--attach", str(pid), "--time-limit", "150s", "--output", trace],
                              stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        while "Starting recording" not in (xc.stdout.readline() or "Starting recording"):
            pass
        # Stop the recording outright if it grows past 1 GB.
        import threading, signal as _signal
        def guard():
            while xc.poll() is None:
                size = sum(os.stat(os.path.join(d, f)).st_blocks * 512 for d, _, fs in os.walk(trace) for f in fs) if os.path.exists(trace) else 0
                if size > 1e9:
                    sys.stderr.write(f"trace passed {size / 1e9:.1f} GB; stopping it\n")
                    xc.send_signal(_signal.SIGINT)
                    return
                time.sleep(1)
        threading.Thread(target=guard, daemon=True).start()
        time.sleep(3)
    passes = []

    cpu0 = cpu_seconds(pid)
    t0 = time.time()
    for index, (name, direction, speed, seconds) in enumerate(PASSES):
        if trace and index == args.traced_passes and xc.poll() is None:
            import signal
            xc.send_signal(signal.SIGINT)  # the remaining passes are timed, not traced
            xc.communicate()
        start = time.time()
        drive = subprocess.run([os.path.join(BIN, "scrolldrive"), str(pid), str(speed), str(seconds),
                                "--mode", args.mode, "--direction", direction], capture_output=True, text=True)
        out = drive.stdout
        end = time.time()
        if drive.returncode != 0:
            # An idle app's numbers aren't a scroll result: stop everything.
            import signal
            if trace and xc.poll() is None:
                xc.send_signal(signal.SIGINT)
                xc.communicate()
            subprocess.run(["kill", str(pid)])
            sys.exit(f"scrolldrive failed in pass {name} (exit {drive.returncode}); nothing recorded\n{drive.stderr.strip()}")
        passes.append({"name": name, "start": start, "end": end + 0.5, "driver": out.strip()})
        time.sleep(2)
    result["scroll_cpu_pct"] = round(100 * (cpu_seconds(pid) - cpu0) / (time.time() - t0), 1)
    result["after_scroll"] = {"footprint_mb": footprint(pid)}
    result["passes"] = passes
    if trace:
        import signal
        if xc.poll() is None:
            xc.send_signal(signal.SIGINT)  # stop recording now; it saves the trace
            xc.communicate()
        result["trace"] = trace
    result["load_after"] = load()
    subprocess.run(["kill", str(pid)])
    if trace:
        passes_file = os.path.join(HERE, "traces", stamp + ".passes.json")
        json.dump(passes, open(passes_file, "w"))
        result["pid"] = pid
        if args.defer_analysis:
            print(json.dumps(result, indent=1))
            with open(os.path.join(HERE, "results.jsonl"), "a") as f:
                f.write(json.dumps(result) + "\n")
            return
        symbolicated = trace.replace(".trace", "-sym.trace")
        subprocess.run(["xctrace", "symbolicate", "--input", trace, "--dsym", args.dsym, "--output", symbolicated],
                       capture_output=True)
        if os.path.exists(symbolicated):
            shutil.rmtree(trace)
            os.rename(symbolicated, trace)
        analysis = subprocess.run(["python3", os.path.join(HERE, "analyze.py"), trace, "--pid", str(pid), "--passes", passes_file],
                                  capture_output=True, text=True).stdout
        try:
            result["analysis"] = json.loads(analysis)
        except Exception:
            result["analysis_error"] = analysis[-2000:]
    print(json.dumps(result, indent=1))
    with open(os.path.join(HERE, "results.jsonl"), "a") as f:
        f.write(json.dumps(result) + "\n")


main()
