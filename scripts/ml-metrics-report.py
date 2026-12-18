#!/usr/bin/env python3
"""
Aggregates on-device ML & Masking performance metrics from PointAndShoot diagnostics logs
and writes a Markdown report (both per-pull snapshot and cumulative over-time history).

Usage:
    python3 scripts/ml-metrics-report.py --logs-root logs/iphone
    python3 scripts/ml-metrics-report.py --logs-root logs/iphone --snapshot logs/iphone/2026-12-18_195302/diagnostics.log

Parses both structured `[perf] mlperf op=... model=... ms=...` lines and legacy human log lines
(`Depth Anything V2`, `SAM 2.1`, `mask assets`, `people mask`, `canvas bitmap`, `memory warning`).
"""

from __future__ import annotations

import argparse
import glob
import math
import os
import re
import sys
from collections import defaultdict
from dataclasses import dataclass, field
from datetime import datetime
from typing import Dict, List, Optional, Tuple


@dataclass
class Sample:
    timestamp: str
    op: str
    model: str
    ms: float
    ok: bool = True
    thermal: str = "unknown"
    lpm: Optional[int] = None
    mem_mb: Optional[int] = None
    extra: str = ""
    session_id: str = ""


@dataclass
class SessionInfo:
    session_id: str
    launch_ts: str
    build: str = ""
    device: str = ""
    os_ver: str = ""
    thermal_states: set = field(default_factory=set)
    lpm_seen: bool = False
    memory_warnings: List[int] = field(default_factory=list)
    samples: List[Sample] = field(default_factory=list)


TS_RE = re.compile(r"^(\d{2}-\d{2}\s+\d{2}:\d{2}:\d{2}\.\d{3})\s+\[(\w+)\]\s+(.*)$")
LAUNCH_RE = re.compile(r"— launch —\s+([^\·]+?)\s+·\s+built\s+([^\·]+?)\s+·\s+([^\·]+?)\s+·\s+(.+)$")
KV_RE = re.compile(r"(\w+)=([^\s]+)")
THERMAL_RE = re.compile(r"thermal\s+(nominal|fair|serious|critical)")
MEM_WARN_RE = re.compile(r"memory warning \(footprint (\d+) MB\)")

# Legacy regexes so historical logs without `mlperf` still appear in trend reports.
LEGACY_PATTERNS: List[Tuple[re.Pattern, str, str]] = [
    (re.compile(r"Depth Anything V2 loaded in (\d+) ms"), "depth_load", "DepthAnythingV2"),
    (re.compile(r"Depth Anything V2 predicted in (\d+) ms"), "depth_predict", "DepthAnythingV2"),
    (re.compile(r"SAM 2\.1 Tiny loaded in (\d+) ms"), "sam2_load", "SAM2.1Tiny"),
    (re.compile(r"SAM 2\.1 image encoded in (\d+) ms"), "sam2_encode", "SAM2.1Tiny"),
    (re.compile(r"SAM 2\.1 decoded in (\d+) ms"), "sam2_decode", "SAM2.1Tiny"),
    (re.compile(r"mask assets [0-9A-Fa-f]+: built in (\d+) ms"), "assets_total", "MaskAssets"),
    (re.compile(r"people mask [0-9A-Fa-f]+: built in (\d+) ms"), "people_mask", "PeopleMask"),
]
CANVAS_RE = re.compile(r"canvas bitmap (\d+)×(\d+) in (\d+) ms")
EDITOR_OPEN_RE = re.compile(r"editor open [0-9A-Fa-f]+ \([^,]+,\s*(\d+) ms\)")


def percentile(values: List[float], p: float) -> float:
    if not values:
        return 0.0
    s = sorted(values)
    if len(s) == 1:
        return s[0]
    k = (len(s) - 1) * (p / 100.0)
    f = math.floor(k)
    c = math.ceil(k)
    if f == c:
        return s[int(k)]
    return s[f] * (c - k) + s[c] * (k - f)


def fmt_ms(ms: float) -> str:
    if ms >= 1000:
        return f"{ms / 1000:.2f} s"
    return f"{ms:.0f} ms"


def parse_logs(paths: List[str]) -> Tuple[List[Sample], List[SessionInfo]]:
    seen_lines = set()
    ordered_lines: List[Tuple[str, str, str]] = []

    for path in sorted(paths):
        if not os.path.isfile(path):
            continue
        with open(path, "r", encoding="utf-8", errors="replace") as f:
            for raw in f:
                line = raw.strip()
                m = TS_RE.match(line)
                if not m:
                    continue
                ts, cat, msg = m.group(1), m.group(2), m.group(3)
                key = (ts, cat, msg)
                if key in seen_lines:
                    continue
                seen_lines.add(key)
                ordered_lines.append(key)

    ordered_lines.sort(key=lambda x: x[0])

    sessions: List[SessionInfo] = []
    cur_session = SessionInfo(session_id="pre-launch", launch_ts="unknown")
    cur_thermal = "unknown"
    cur_lpm: Optional[int] = None
    all_samples: List[Sample] = []

    # Track whether a structured mlperf line immediately follows a legacy line at the same timestamp
    # so we don't double-count the same event.
    structured_keys = set()
    for ts, cat, msg in ordered_lines:
        if msg.startswith("mlperf "):
            kv = dict(KV_RE.findall(msg[len("mlperf "):]))
            if "op" in kv and "ms" in kv:
                structured_keys.add((ts[:14], kv["op"], kv["ms"]))

    for ts, cat, msg in ordered_lines:
        lm = LAUNCH_RE.search(msg)
        if lm:
            if cur_session.samples or cur_session.memory_warnings:
                sessions.append(cur_session)
            cur_session = SessionInfo(
                session_id=ts,
                launch_ts=ts,
                build=f"{lm.group(1).strip()} ({lm.group(2).strip()})",
                device=lm.group(3).strip(),
                os_ver=lm.group(4).strip(),
            )
            cur_thermal = "unknown"
            cur_lpm = None
            continue

        tm = THERMAL_RE.search(msg)
        if tm:
            cur_thermal = tm.group(1)
            cur_session.thermal_states.add(cur_thermal)
        if "Low Power Mode" in msg:
            cur_lpm = 1
            cur_session.lpm_seen = True

        mw = MEM_WARN_RE.search(msg)
        if mw:
            cur_session.memory_warnings.append(int(mw.group(1)))
            continue

        # 1. Structured `[perf] mlperf ...`
        if msg.startswith("mlperf "):
            kv = dict(KV_RE.findall(msg[len("mlperf "):]))
            op = kv.get("op")
            model = kv.get("model", "unknown")
            if op and "ms" in kv:
                try:
                    ms_val = float(kv["ms"])
                except ValueError:
                    continue
                thermal = kv.get("thermal", cur_thermal)
                lpm = int(kv["lpm"]) if kv.get("lpm", "").isdigit() else cur_lpm
                mem = int(kv["mem_mb"]) if kv.get("mem_mb", "").isdigit() else None
                ok = kv.get("ok", "1") != "0"
                if thermal != "unknown":
                    cur_session.thermal_states.add(thermal)
                if lpm == 1:
                    cur_session.lpm_seen = True
                s = Sample(
                    timestamp=ts, op=op, model=model, ms=ms_val, ok=ok,
                    thermal=thermal, lpm=lpm, mem_mb=mem,
                    extra=msg, session_id=cur_session.session_id,
                )
                all_samples.append(s)
                cur_session.samples.append(s)
            continue

        # 2. Canvas render timing (split fit vs zoomed > 2500 px)
        cm = CANVAS_RE.search(msg)
        if cm:
            w, h, ms_val = int(cm.group(1)), int(cm.group(2)), float(cm.group(3))
            op = "canvas_zoomed" if max(w, h) > 2500 else "canvas_fit"
            s = Sample(
                timestamp=ts, op=op, model="CanvasMetal", ms=ms_val, ok=True,
                thermal=cur_thermal, lpm=cur_lpm, extra=f"{w}x{h}",
                session_id=cur_session.session_id,
            )
            all_samples.append(s)
            cur_session.samples.append(s)
            continue

        # 3. Editor open timing
        em = EDITOR_OPEN_RE.search(msg)
        if em:
            s = Sample(
                timestamp=ts, op="editor_open", model="RAWDevelop", ms=float(em.group(1)),
                ok=True, thermal=cur_thermal, lpm=cur_lpm, session_id=cur_session.session_id,
            )
            all_samples.append(s)
            cur_session.samples.append(s)
            continue

        # 4. Legacy ML/Mask timing lines (skip if identical structured line already exists)
        for pat, op, model in LEGACY_PATTERNS:
            pm = pat.search(msg)
            if pm:
                ms_str = pm.group(1)
                if (ts[:14], op, ms_str) in structured_keys:
                    break
                s = Sample(
                    timestamp=ts, op=op, model=model, ms=float(ms_str), ok=True,
                    thermal=cur_thermal, lpm=cur_lpm, session_id=cur_session.session_id,
                )
                all_samples.append(s)
                cur_session.samples.append(s)
                break

    if cur_session.samples or cur_session.memory_warnings:
        sessions.append(cur_session)

    return all_samples, sessions


OP_LABELS = {
    "sam2_load": "SAM 2.1 Tiny — Load",
    "sam2_encode": "SAM 2.1 Tiny — Image Encode (1024 px)",
    "sam2_decode": "SAM 2.1 Tiny — Prompt Decode",
    "depth_load": "Depth Anything V2 — Load",
    "depth_predict": "Depth Anything V2 — Depth Map",
    "vision_person_inst": "Apple Vision — Person Instances (iOS 17)",
    "vision_fg_inst": "Apple Vision — Foreground Instances",
    "vision_tap_snap": "Apple Vision — Instance Tap Snap",
    "vision_box_snap": "Apple Vision — Instance Box Snap",
    "classic_tap": "Classic — OKLab + Depth Geodesic Tap",
    "classic_box": "Classic — Dual-Geodesic Box/Lasso",
    "classic_similar": "Classic — All Similar Texture Match",
    "people_mask": "PeopleMask — Legacy Vision/Apple",
    "assets_total": "Mask Assets — Total Per-Shot Setup",
    "editor_open": "Editor — Open & Develop RAW",
    "canvas_fit": "Canvas — Fit Preview Frame (≤2400 px)",
    "canvas_zoomed": "Canvas — Zoomed Frame (>2500 px)",
}

OP_ORDER = list(OP_LABELS.keys())


def render_markdown(title: str, samples: List[Sample], sessions: List[SessionInfo], source_count: int) -> str:
    now = datetime.now().strftime("%Y-%m-%d %H:%M:%S")
    devices = sorted({s.device for s in sessions if s.device})
    oses = sorted({s.os_ver for s in sessions if s.os_ver})
    mem_warns = [m for s in sessions for m in s.memory_warnings]

    lines: List[str] = [
        f"# {title}",
        "",
        f"- **Generated:** {now}",
        f"- **Log files scanned:** {source_count} · **Sessions:** {len(sessions)} · **Total timing samples:** {len(samples)}",
        f"- **Device(s):** {', '.join(devices) if devices else 'unknown'} ({', '.join(oses) if oses else 'unknown OS'})",
        f"- **Memory warnings:** {len(mem_warns)}" + (f" (peak footprint **{max(mem_warns)} MB**)" if mem_warns else " (none)"),
        "",
    ]

    if not samples:
        lines.append("_No ML or masking performance samples found in these logs yet._")
        lines.append("")
        return "\n".join(lines)

    # 1. Per-Operation Summary Table
    grouped: Dict[str, List[Sample]] = defaultdict(list)
    for s in samples:
        grouped[s.op].append(s)

    ordered_ops = [op for op in OP_ORDER if op in grouped] + sorted(op for op in grouped if op not in OP_ORDER)

    lines += [
        "## Model & Pipeline Latency Summary",
        "",
        "| Operation | Model | Count | Success | Median (p50) | p95 | Min | Max | Peak RAM |",
        "| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |",
    ]
    for op in ordered_ops:
        rows = grouped[op]
        ms_vals = [r.ms for r in rows]
        ok_pct = 100.0 * sum(1 for r in rows if r.ok) / len(rows)
        mems = [r.mem_mb for r in rows if r.mem_mb is not None]
        peak_mem = f"{max(mems)} MB" if mems else "—"
        label = OP_LABELS.get(op, op)
        model = rows[-1].model
        lines.append(
            f"| {label} | `{model}` | {len(rows)} | {ok_pct:.0f}% | "
            f"**{fmt_ms(percentile(ms_vals, 50))}** | {fmt_ms(percentile(ms_vals, 95))} | "
            f"{fmt_ms(min(ms_vals))} | {fmt_ms(max(ms_vals))} | {peak_mem} |"
        )
    lines.append("")

    # 2. Thermal / Low Power Mode Breakdown (for ML + Canvas ops)
    ml_ops = [op for op in ordered_ops if op in {
        "sam2_load", "sam2_encode", "sam2_decode", "depth_load", "depth_predict",
        "vision_person_inst", "vision_fg_inst", "assets_total", "canvas_fit", "canvas_zoomed",
    }]
    thermal_rows = []
    for op in ml_ops:
        cool = [r.ms for r in grouped[op] if r.thermal in ("nominal", "fair")]
        hot = [r.ms for r in grouped[op] if r.thermal in ("serious", "critical")]
        lpm_on = [r.ms for r in grouped[op] if r.lpm == 1]
        lpm_off = [r.ms for r in grouped[op] if r.lpm == 0]
        if cool or hot or (lpm_on and lpm_off):
            thermal_rows.append((
                OP_LABELS.get(op, op),
                f"{fmt_ms(percentile(cool, 50))} (n={len(cool)})" if cool else "—",
                f"{fmt_ms(percentile(hot, 50))} (n={len(hot)})" if hot else "—",
                f"{fmt_ms(percentile(lpm_off, 50))} (n={len(lpm_off)})" if lpm_off else "—",
                f"{fmt_ms(percentile(lpm_on, 50))} (n={len(lpm_on)})" if lpm_on else "—",
            ))
    if thermal_rows:
        lines += [
            "## Thermal & Low Power Mode Impact (Median Latency)",
            "",
            "| Operation | Nominal / Fair | Serious / Critical | Normal Power | Low Power Mode |",
            "| --- | ---: | ---: | ---: | ---: |",
        ]
        for row in thermal_rows:
            lines.append(f"| {row[0]} | {row[1]} | {row[2]} | {row[3]} | {row[4]} |")
        lines.append("")

    # 3. Session-by-Session Trend Over Time (last 15 sessions)
    recent_sessions = [s for s in sessions if s.samples or s.memory_warnings][-15:]
    if recent_sessions:
        lines += [
            "## Session Timeline (Most Recent First)",
            "",
            "| Launch | Build | Thermal / LPM | Depth V2 | SAM 2 Enc / Dec | Classic | Canvas Fit / Zoom | Mem Warnings |",
            "| --- | --- | --- | ---: | ---: | ---: | ---: | ---: |",
        ]
        for sess in reversed(recent_sessions):
            by_op: Dict[str, List[float]] = defaultdict(list)
            for s in sess.samples:
                by_op[s.op].append(s.ms)

            def p50(op_key: str) -> str:
                return fmt_ms(percentile(by_op[op_key], 50)) if by_op[op_key] else "—"

            sam_str = f"{p50('sam2_encode')} / {p50('sam2_decode')}" if (by_op["sam2_encode"] or by_op["sam2_decode"]) else "—"
            classic_vals = by_op["classic_tap"] + by_op["classic_box"]
            classic_str = fmt_ms(percentile(classic_vals, 50)) if classic_vals else "—"
            canvas_str = f"{p50('canvas_fit')} / {p50('canvas_zoomed')}" if (by_op["canvas_fit"] or by_op["canvas_zoomed"]) else "—"
            thermal_str = "/".join(sorted(sess.thermal_states)) if sess.thermal_states else "—"
            if sess.lpm_seen:
                thermal_str += " (LPM)"
            mw_str = f"{len(sess.memory_warnings)} (max {max(sess.memory_warnings)} MB)" if sess.memory_warnings else "0"
            lines.append(
                f"| {sess.launch_ts} | {sess.build or '—'} | {thermal_str} | {p50('depth_predict')} | "
                f"{sam_str} | {classic_str} | {canvas_str} | {mw_str} |"
            )
        lines.append("")

    lines += [
        "---",
        "_Auto-generated by `scripts/ml-metrics-report.py` via `scripts/iphone-logs.sh` / `scripts/deploy-iphone.sh`. See `docs/ml-metrics-guide.md`._",
        "",
    ]
    return "\n".join(lines)


def print_terminal_summary(samples: List[Sample], sessions: List[SessionInfo], report_path: str) -> None:
    grouped: Dict[str, List[Sample]] = defaultdict(list)
    for s in samples:
        grouped[s.op].append(s)
    key_ops = [op for op in ["depth_predict", "sam2_encode", "sam2_decode", "vision_person_inst",
                             "vision_fg_inst", "classic_tap", "classic_box", "canvas_fit", "canvas_zoomed"]
               if op in grouped]
    print(f"  ML metrics report → {report_path}")
    if not key_ops:
        print("    (no ML/mask timing samples recorded yet)")
        return
    for op in key_ops:
        vals = [r.ms for r in grouped[op]]
        print(f"    {op:20s} n={len(vals):<3d} p50={fmt_ms(percentile(vals, 50)):>8s}  p95={fmt_ms(percentile(vals, 95)):>8s}  max={fmt_ms(max(vals)):>8s}")
    mem_warns = [m for s in sessions for m in s.memory_warnings]
    if mem_warns:
        print(f"    memory warnings      n={len(mem_warns):<3d} peak={max(mem_warns)} MB")


def main() -> int:
    ap = argparse.ArgumentParser(description="Generate Markdown ML & masking latency reports from iPhone diagnostics logs.")
    ap.add_argument("--logs-root", default="logs/iphone", help="Root folder containing pulled timestamped log directories.")
    ap.add_argument("--snapshot", default="", help="Optional single diagnostics.log to write a sibling ml-metrics.md for.")
    ap.add_argument("--out", default="", help="Optional explicit output path for cumulative report (default: <logs-root>/ml-metrics.md).")
    ap.add_argument("--quiet", action="store_true", help="Suppress terminal summary output.")
    args = ap.parse_args()

    # 1. Per-snapshot report (if provided)
    if args.snapshot and os.path.isfile(args.snapshot):
        snap_samples, snap_sessions = parse_logs([args.snapshot])
        snap_md = render_markdown("ML & Masking Metrics — Snapshot", snap_samples, snap_sessions, source_count=1)
        snap_out = os.path.join(os.path.dirname(args.snapshot), "ml-metrics.md")
        with open(snap_out, "w", encoding="utf-8") as f:
            f.write(snap_md)

    # 2. Cumulative over-time report across all pulled logs
    pattern = os.path.join(args.logs_root, "*", "diagnostics.log")
    all_logs = sorted(glob.glob(pattern))
    if args.snapshot and os.path.isfile(args.snapshot) and args.snapshot not in all_logs:
        all_logs.append(args.snapshot)

    cum_samples, cum_sessions = parse_logs(all_logs)
    cum_md = render_markdown("ML & Masking Metrics — Cumulative Over Time", cum_samples, cum_sessions, source_count=len(all_logs))
    os.makedirs(args.logs_root, exist_ok=True)
    cum_out = args.out or os.path.join(args.logs_root, "ml-metrics.md")
    with open(cum_out, "w", encoding="utf-8") as f:
        f.write(cum_md)

    if not args.quiet:
        print_terminal_summary(cum_samples, cum_sessions, cum_out)
    return 0


if __name__ == "__main__":
    sys.exit(main())
