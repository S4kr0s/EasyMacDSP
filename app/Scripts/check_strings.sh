#!/bin/bash
# Checks every localizable string in EasyMacDSP has a German translation (`--list` prints keys).
set -euo pipefail
cd "$(dirname "$0")/.."
python3 Scripts/string_lint.py >/dev/null || { python3 Scripts/string_lint.py; exit 1; }
OUT="$(mktemp -d)"; trap 'rm -rf "$OUT"' EXIT
[ ! -d /Applications/Xcode.app ] || export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
swift build --product EasyMacDSP -Xswiftc -emit-localized-strings -Xswiftc -emit-localized-strings-path -Xswiftc "$OUT" >"$OUT/build.log" 2>&1 || { tail -30 "$OUT/build.log"; exit 1; }
python3 - "$OUT" "${1:-}" <<'PY'
import glob, json, os, sys
out, mode = sys.argv[1], sys.argv[2]
app = {os.path.splitext(os.path.basename(p))[0] for p in glob.glob('Sources/UR44Mixer/*.swift')}
absent = sorted(n for n in app if not os.path.exists(os.path.join(out, n + '.stringsdata')))
if absent: sys.exit("error: no extracted strings for " + ", ".join(f"{n}.swift" for n in absent))
keys = {}
for name in app:
    for entries in json.load(open(os.path.join(out, name + '.stringsdata'))).get('tables', {}).values():
        for e in entries: keys.setdefault(e['key'], f"{name}.swift:{e['location']['startingLine']}")
if not keys: sys.exit("error: the compiler extracted no localizable strings")
if mode == '--list':
    for k in sorted(keys): print(json.dumps(k, ensure_ascii=False))
    sys.exit(0)
try: de = json.loads(os.popen("plutil -convert json -o - 'Resources/de.lproj/Localizable.strings'").read() or '{}')
except json.JSONDecodeError: sys.exit("error: Resources/de.lproj/Localizable.strings is not a valid .strings file")
missing, unused = sorted(k for k in keys if k not in de), sorted(k for k in de if k not in keys)
sys.path.insert(0, 'Scripts'); from string_lint import flagged_lines
lint = [f"{os.path.basename(p)}:{i}: {l.strip()[:110]}" for p in sorted(glob.glob('Sources/UR44Mixer/*.swift')) for i, l in flagged_lines(open(p).readlines())]
for k in missing: print(f"missing German translation: {json.dumps(k, ensure_ascii=False)} ({keys[k]})")
for l in lint: print(f"literal shown without localization: {l}")
for k in unused: print(f"note: unused German key {json.dumps(k, ensure_ascii=False)}")
if missing or lint: sys.exit(f"{len(missing)} missing, {len(lint)} unlocalized literal(s)")
print(f"ok: {len(keys)} strings, all translated")
PY
