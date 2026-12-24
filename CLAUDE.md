# EasyMacDSP

Native replacement for Steinberg's dspMixFx UR44 editor.

- `app/` — EasyMacDSP (SwiftUI, SwiftPM, macOS 15+, Apple Silicon): the app, `UR44Kit` (protocol) and `ur44check` (CLI check). See `app/CLAUDE.md`.
- `re/` — reverse-engineering material: `PROTOCOL.md`, analysis tables and spy tools (raw captures are not in the repo). `app/Scripts/gen_tables.py` reads `re/analysis`; keep the two folders side by side.
- `VERSION` is the single version source.
