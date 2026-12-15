# Benchmark baseline

`make bench` (release bundle, in-process; see `Sources/Manager/App/Bench.swift`).
Machine was heavily loaded (load avg ~12, swapping), so treat wall times as ±50%;
compare runs taken back to back.

Baseline: commit f0f8e6a (before perf work), Apple Silicon, macOS 26.

| metric | run 1 | run 2 |
|---|---|---|
| footprint_mb.launch_1pane | 25.9 | 25.7 |
| footprint_mb.4panes | 37.6 | 41.5 |
| footprint_mb.9panes | 41.9 | 47.8 |
| idle_cpu_ms_per_s.9panes (inflated, see below) | 25.4 | 32.6 |
| idle_wakeups_per_s.9panes | 0.25 | 0.60 |
| flood_2M_lines.wall_s | 2.14 | 2.18 |
| flood_2M_lines.cpu_s | 0.90 | 0.89 |
| footprint_mb.after_flood | 47.5 | 108.7 |
| footprint_mb.closed_back_to_1 | 48.5 | 55.1 |
| explorer_setroot_main_ms (67 entries) | 61.8 | 159.6 |
| viewer_open_2mb.main_ms | 2083 | 1618 |
| viewer_open_2mb.footprint_delta_mb | 333.7 | 550.7 |
| binary_bytes | 6,405,104 | — |

Findings:
- Viewer (load + syntax highlight of a 2 MB file) dominates everything: ~2 s main-thread block, +330–550 MB.
- ~~Idle app with 9 shells still uses ~3% of a core.~~ Measurement artefact (corrected
  in a later commit): the idle window also billed the bench's own `top` spawn and the
  last shells' startup. Measured cleanly, idle is 0.2–5.6 ms CPU/s with the window
  visible, and 0 ms/s from outside (`ps`) for a 1-pane app.
- Footprint does not return after closing 8 panes.

## Renderer comparison (commit after dcfdc94; `MANAGER_METAL=0|1 make bench`, interleaved runs)

| metric | CoreGraphics | Metal |
|---|---|---|
| footprint_mb.launch_1pane | 25.4 / 25.6 | 92.7 / 91.9 |
| idle_cpu_ms_per_s.9panes (visible) | 0.25 | 0.31 |
| flood_2M_lines.wall_s | 4.38 / 4.81 | 4.00 / 4.11 |
| flood_2M_lines.cpu_s | 1.80 / 2.55 | 1.79 / 1.58 |

Metal costs ~66 MB more up front (device, pipelines, glyph atlas) for ~10% faster
floods; idle is a tie. Default stays CoreGraphics pending a decision.
Footprint at 4/9 panes swings ±60 MB run to run under memory pressure; not comparable.
