#!/usr/bin/env python3
"""Lint for English literals that reach the screen without localization (used by check_strings.sh).
Run directly to self-test the patterns: python3 Scripts/string_lint.py"""
import re, sys

# Literals handed to String parameters that are shown as is.
pat = re.compile(r'\b(help|hazardConfirmation|description): "|StatusChip\("|SectionLabel\("(?!REV-X")|\brow\("|self\.error = "(?!\\\()|options: \["[A-Z][a-z]')
# English words and sentences put into a variable, returned or picked by a ternary bypass both the compiler's extraction
# and the call-site patterns above (e.g. `let note = "Plug it in"` … `Text(note)`).
# Lines that are never shown (diagnostics text) say so with `// not shown`.
var_pat = re.compile(r'(\b(let|var) \w+(: String\??)? = \(*|\breturn \(*|[?:] |\?\? |= \(*)"(?:[A-Z][a-z]+(?:"|[ ,.:][^"]*[a-z])|[a-z]+ [a-z][^"]*")')
# A single lowercase word, only when stored or returned (any length: `let s = "no"` … `Text(s)` shows English too).
word_pat = re.compile(r'(\b(let|var) \w+(: String\??)? = |\breturn )"[a-z]{2,}"')


# Text(verbatim:) skips localization: words in it (interpolated values aside) are shown as written.
verbatim_pat = re.compile(r'\bverbatim: "[^"]*[A-Za-z]{2}')


def logical_lines(lines):
    """(first line number, text) per statement piece: a line ending in `=`, `return`, `?`, `:` or `??` is joined with
    the next one, so `let status =` with the literal on the following line is linted as one."""
    out, start, buf = [], None, ''
    for i, line in enumerate(lines, 1):
        if start is None: start = i
        buf = (buf + ('' if buf.endswith('(') else ' ') + line.strip()) if buf else line.rstrip('\n')
        if not re.search(r'(=|\breturn|\?|:|\?\?|\()\s*$', line.split('//')[0]):
            out.append((start, buf)); start, buf = None, ''
    if buf: out.append((start, buf))
    return out


def flagged_lines(lines):
    """(line number, text) of each unlocalized literal: every line on its own (a localized part elsewhere in the same
    statement must not hide it) and every statement joined by logical_lines (a literal on the line after `let x =`)."""
    seen, out = set(), []
    for i, text in list(enumerate(lines, 1)) + logical_lines(lines):
        if i not in seen and unlocalized(text): seen.add(i); out.append((i, text))
    return sorted(out)


def unlocalized(line):
    """True when the source line shows an English literal that is not localized."""
    if pat.search(line): return True
    if verbatim_pat.search(re.sub(r'\\\([^)]*\)', '', line)) and '// not shown' not in line: return True
    if not (var_pat.search(line) or word_pat.search(line)): return False
    return 'String(localized' not in line and 'LocalizedStringKey' not in line and '// not shown' not in line


if __name__ == '__main__':
    flagged = ['let note = "waiting"', 'let status = "no"', 'var note: String = "Plug it in"', 'return "not connected"', 'x ? "Ready" : y',
               'help: "Hardware peak"', 'StatusChip("Live")', 'self.error = "Failed"', 'Text(verbatim: "waiting")']
    clean = ['let note = String(localized: "waiting")', 'let id = "rec" // not shown', '.help("Hardware peak")', 'if n.id == "rec" {', 'case .idle: "idle" // not shown',
             'let kind = "streamMix"', 'Window("EasyMacDSP", id: "main")', 'Text("Waiting")', 'Text(verbatim: "· \\(level)")']
    bad = [l for l in flagged if not unlocalized(l)] + [l for l in clean if unlocalized(l)]
    joined = [t for _, t in logical_lines(['let status =\n', '    "Plug it in"\n', 'Text(status)\n'])]
    if not any(unlocalized(t) for t in joined): bad.append('multiline: let status = / "Plug it in"')
    if [n for n, _ in logical_lines(['a =\n', '"b"\n', 'c\n'])] != [1, 3]: bad.append('multiline: line numbers')
    if not flagged_lines(['let status = ready ? "Ready" :\n', '    String(localized: "Disconnected")\n']):
        bad.append('multiline: a localized second branch hides "Ready"')
    if flagged_lines(['let status =\n', '    String(localized: "Plug it in")\n']): bad.append('multiline: localized literal flagged')
    if not flagged_lines(['let status: String = (\n', '    "Plug it in"\n', ')\n']): bad.append('multiline: parenthesized literal')
    for l in bad: print(f"wrong verdict: {l}")
    sys.exit(1 if bad else print(f"ok: {len(flagged) + len(clean)} lint cases"))
