# EasyMacDSP

Native replacement for Steinberg's dspMixFx UR44 editor.

- `app/` — EasyMacDSP (SwiftUI, SwiftPM, macOS 15+, Apple Silicon): the app, `UR44Kit` (protocol) and `ur44check` (CLI check). See `app/CLAUDE.md`.
- `re/` — reverse-engineering material: `PROTOCOL.md`, analysis tables and spy tools (raw captures are not in the repo). `app/Scripts/gen_tables.py` reads `re/analysis`; keep the two folders side by side.
- `VERSION` is the single version source.

<!-- tix:agents:begin -->
tix holds this repo's tickets. Use it only when Philipp mentions tix or a ticket, or in a tix run (`TIX_RUN` or `TIX_BATCH` set, or a folder under `~/Projects/.tix-wt`); otherwise work on a branch with a PR to main. In a tix run, run `tix claim <id>`; it prints your steps. Coordinators: `tix procedure coordinator --project EMD`.
<!-- tix:agents:end -->
