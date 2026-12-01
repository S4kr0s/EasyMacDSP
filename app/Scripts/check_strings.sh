#!/bin/bash
# Checks that every localizable string in the app has a German translation.
#   Scripts/check_strings.sh            compare the compiler's list with Resources/de.lproj/Localizable.strings
#   Scripts/check_strings.sh --list     print the keys the compiler found
# The compiler (-emit-localized-strings) lists every literal passed as LocalizedStringKey,
# String.LocalizationValue or String(localized:). It also flags literals passed where they are not
# localized (help:, StatusChip, row(...), errors) so they can't slip in untranslated.
set -euo pipefail
cd "$(dirname "$0")/.."
python3 Scripts/string_lint.py >/dev/null || { python3 Scripts/string_lint.py; exit 1; }   # the lint's own cases
OUT="$(mktemp -d)"; trap 'rm -rf "$OUT"' EXIT
[ -d /Applications/Xcode.app ] && export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
swift build --product EasyMacDSP -Xswiftc -emit-localized-strings -Xswiftc -emit-localized-strings-path -Xswiftc "$OUT" >"$OUT/build.log" 2>&1 \
    || { tail -30 "$OUT/build.log"; exit 1; }
python3 - "$OUT" "${1:-}" <<'PY'
import json, os, re, sys, glob
out, mode = sys.argv[1], sys.argv[2]
app = {os.path.splitext(os.path.basename(p))[0] for p in glob.glob('Sources/UR44Mixer/*.swift')}
# The compiler writes a .stringsdata file for every source file (empty or not); a missing one means the
# extraction did not cover that file, so its strings would go unchecked.
absent = sorted(n for n in app if not os.path.exists(os.path.join(out, n + '.stringsdata')))
if absent:
    sys.exit("error: no extracted strings for " + ", ".join(f"{n}.swift" for n in absent) + "; the check cannot run")
keys = {}
for name in app:
    p = os.path.join(out, name + '.stringsdata')
    for table, entries in json.load(open(p)).get('tables', {}).items():
        for e in entries:
            keys.setdefault(e['key'], f"{name}.swift:{e['location']['startingLine']}")
if not keys: sys.exit("error: the compiler extracted no localizable strings; the check cannot run")
if mode == '--list':
    for k in sorted(keys): print(json.dumps(k, ensure_ascii=False))
    sys.exit(0)
def load(path):
    try:
        return json.loads(os.popen(f"plutil -convert json -o - '{path}'").read() or '{}')
    except json.JSONDecodeError:
        sys.exit(f"error: {path} is not a valid .strings file")
de = load('Resources/de.lproj/Localizable.strings')
missing = sorted(k for k in keys if k not in de)
unused = sorted(k for k in de if k not in keys)
sys.path.insert(0, 'Scripts')
from string_lint import flagged_lines
lint = []
for p in sorted(glob.glob('Sources/UR44Mixer/*.swift')):
    for i, line in flagged_lines(open(p).readlines()):
        lint.append(f"{os.path.basename(p)}:{i}: {line.strip()[:110]}")
for k in missing: print(f"missing German translation: {json.dumps(k, ensure_ascii=False)} ({keys[k]})")
for l in lint: print(f"literal shown without localization: {l}")
for k in unused: print(f"note: unused German key {json.dumps(k, ensure_ascii=False)}")
if missing or lint: sys.exit(f"{len(missing)} missing, {len(lint)} unlocalized literal(s)")
print(f"ok: {len(keys)} strings, all translated")
PY
