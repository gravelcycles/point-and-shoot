# On-Device ML & Masking Metrics Guide

Every log pull from a connected iPhone automatically parses on-device ML, Vision, Classic Edge, and Canvas performance metrics and writes clean Markdown reports so we can track model speed, RAM usage, and thermal/Low-Power-Mode behavior over time.

## Quick Workflow

| Command | What it does |
| --- | --- |
| `scripts/iphone-logs.sh` | Pulls `diagnostics.log` + new `.ips` crashes into `logs/iphone/<timestamp>/`, writes `<timestamp>/ml-metrics.md`, updates cumulative **`logs/iphone/ml-metrics.md`**, and prints a p50/p95/max summary table. (To clear `diagnostics.log` safely, use in-app **Settings → Diagnostics** — never use `devicectl device copy to --remove-existing-content`, which wipes the entire app container.) |
| `scripts/deploy-iphone.sh` | Runs the same log & metrics pull automatically before installing each new build (skip with `LOGS=0`). |
| `python3 scripts/ml-metrics-report.py` | Rebuilds `logs/iphone/ml-metrics.md` from all previously pulled `logs/iphone/*/diagnostics.log` snapshots (deduplicating repeated lines across pulls). |
| `scripts/iphone-logs.sh live` | Relaunches the app and streams live `[perf] mlperf ...` lines in the terminal. |

> **Note:** `logs/` is gitignored because logs contain local photo timestamps and device info. Never commit files from `logs/`.

## What Every Log Collector Reports

`scripts/iphone-common.sh` (`pull_logs`) invokes `scripts/ml-metrics-report.py` on every pull. Both `logs/iphone/ml-metrics.md` (cumulative across all sessions) and `logs/iphone/<timestamp>/ml-metrics.md` (single snapshot) include:

1. **Model & Pipeline Latency Summary** — Count, Success %, Median (`p50`), `p95`, Min, Max, and Peak RAM (`MB`) for every tracked operation:
   - `sam2_load` / `sam2_encode` / `sam2_decode` (`SAM2.1Tiny`)
   - `depth_load` / `depth_predict` (`DepthAnythingV2`)
   - `vision_person_inst` / `vision_fg_inst` / `vision_tap_snap` / `vision_box_snap` (`VisionPersonInst` / `VisionForegroundInst` / `VisionInstance`)
   - `classic_tap` / `classic_box` / `classic_similar` (`ClassicGeodesic` / `ClassicDualGeodesic` / `ClassicTexture`)
   - `assets_total` (`MaskAssets`), `editor_open` (`RAWDevelop`), `canvas_fit` (≤2400 px), `canvas_zoomed` (>2500 px)
2. **Thermal & Low Power Mode Impact** — Side-by-side median latency for `nominal/fair` vs `serious/critical` thermal states and Normal Power vs Low Power Mode.
3. **Session Timeline** — Most-recent-first table per launch/build showing Depth V2, SAM 2 encode/decode, Classic, Canvas fit/zoomed latencies, thermal state, and iOS memory warnings (`phys_footprint` MB).

## Structured Log Format (`[perf] mlperf`)

Emitted by `MLMetrics.record(...)` in `PointAndShoot/Editor/MLMaskEngine.swift`:

```text
[perf] mlperf op=sam2_encode model=SAM2.1Tiny ms=1420 ok=1 thermal=fair lpm=0 mem_mb=512 size=1024x1024
[perf] mlperf op=sam2_decode model=SAM2.1Tiny ms=28 ok=1 thermal=fair lpm=0 mem_mb=512 prompts=1 score=0.94
[perf] mlperf op=depth_predict model=DepthAnythingV2 ms=237 ok=1 thermal=fair lpm=1 mem_mb=428 size=518x392->384x512
[perf] mlperf op=classic_tap model=ClassicGeodesic ms=14 ok=1 thermal=nominal lpm=0 mem_mb=310 depth_barrier=1
```

Any new on-device model or segmentation backend added to the app should call `MLMetrics.record(op:model:ms:ok:extra:)` so it automatically appears in every pulled `ml-metrics.md` report.
