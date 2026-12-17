#!/usr/bin/env python3
"""Lint for English literals reaching the screen without localization (used by check_strings.sh)."""
import re, sys
pat = re.compile(r'\b(help|hazardConfirmation|description): "|StatusChip\("|SectionLabel\("(?!REV-X")|\brow\("|self\.error = "(?!\\\()|options: \["[A-Z][a-z]')
var_pat = re.compile(r'(\b(let|var) \w+(: String\??)? = \(*|\breturn \(*|[?:] |\?\? |= \(*)"(?:[A-Z][a-z]+(?:"|[ ,.:][^"]*[a-z])|[a-z]+ [a-z][^"]*")')
word_pat = re.compile(r'(\b(let|var) \w+(: String\??)? = |\breturn )"[a-z]{2,}"')
verbatim_pat = re.compile(r'\bverbatim: "[^"]*[A-Za-z]{2}')

def logical_lines(lines):
    out, start, buf = [], None, ''
    for i, line in enumerate(lines, 1):
        if start is None: start = i
        buf = (buf + ('' if buf.endswith('(') else ' ') + line.strip()) if buf else line.rstrip('\n')
        if not re.search(r'(=|\breturn|\?|:|\?\?|\()\s*$', line.split('//')[0]): out.append((start, buf)); start, buf = None, ''
    return out + ([(start, buf)] if buf else [])

def unlocalized(line):
    if pat.search(line) or (verbatim_pat.search(re.sub(r'\\\([^)]*\)', '', line)) and '// not shown' not in line): return True
    return bool(var_pat.search(line) or word_pat.search(line)) and 'String(localized' not in line and 'LocalizedStringKey' not in line and '// not shown' not in line

def flagged_lines(lines):
    seen, out = set(), []
    for i, t in list(enumerate(lines, 1)) + logical_lines(lines):
        if i not in seen and unlocalized(t): seen.add(i); out.append((i, t))
    return sorted(out)

if __name__ == '__main__':
    flagged = ['let note = "waiting"', 'let status = "no"', 'var note: String = "Plug it in"', 'return "not connected"', 'x ? "Ready" : y', 'help: "Hardware peak"', 'StatusChip("Live")', 'self.error = "Failed"', 'Text(verbatim: "waiting")']
    clean = ['let note = String(localized: "waiting")', 'let id = "rec" // not shown', '.help("Hardware peak")', 'if n.id == "rec" {', 'case .idle: "idle" // not shown', 'let kind = "streamMix"', 'Window("EasyMacDSP", id: "main")', 'Text("Waiting")', 'Text(verbatim: "· \\(level)")']
    bad = [l for l in flagged if not unlocalized(l)] + [l for l in clean if unlocalized(l)]
    if not any(unlocalized(t) for _, t in logical_lines(['let status =\n', '    "Plug it in"\n', 'Text(status)\n'])): bad.append('multiline: let status = / "Plug it in"')
    if [n for n, _ in logical_lines(['a =\n', '"b"\n', 'c\n'])] != [1, 3]: bad.append('multiline: line numbers')
    if not flagged_lines(['let status = ready ? "Ready" :\n', '    String(localized: "Disconnected")\n']): bad.append('multiline: a localized second branch hides "Ready"')
    if flagged_lines(['let status =\n', '    String(localized: "Plug it in")\n']): bad.append('multiline: localized literal flagged')
    if not flagged_lines(['let status: String = (\n', '    "Plug it in"\n', ')\n']): bad.append('multiline: parenthesized literal')
    for l in bad: print(f"wrong verdict: {l}")
    sys.exit(1 if bad else print(f"ok: {len(flagged) + len(clean)} lint cases"))
