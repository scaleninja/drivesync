#!/usr/bin/env python3
"""Find user-facing text that is not localized.

The String Catalog only ever sees strings the Swift compiler extracts, which means
`Text("…")` and `String(localized: "…")`. A plain Swift literal assigned to something the user
reads is invisible to the extractor, to `Tools/update-catalog.py` and to the localization tests,
so it silently ships in English. This script looks for that shape.

    python3 Tools/check-strings.py

Exits non-zero when it finds one. Add a `// not-user-facing` comment on the line to silence a
false positive.
"""
import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent / "DriveSync"

# Assignments and calls whose value is shown to a person.
SINKS = [
    r"statusMessage\s*=",
    r"errorMessage\s*=",
    r"summaryText\s*=",
    r"completionMessage\s*=",
    r"panel\.(title|message|prompt)\s*=",
    r"InfoBox\(\s*style:\s*\.\w+,\s*text:",
    r"\blink\(",          # the About window's clickable labels (AppKit, plain String)
    r"\.failed\(",
    r"\.skipped\(",
    r"\.unreachable\(",
    r"\breturn\b",  # a String-returning helper feeding the UI
]
SINK = re.compile("|".join(SINKS))
LITERAL = re.compile(r'"(?:[^"\\]|\\.){4,}"')
# Swift interpolation makes one literal look like several; drop the fragments between them.
INTERPOLATED = re.compile(r'\\\(')
# Comparisons against dsync's own output are not text we show.
COMPARISON = re.compile(r"==|!=|hasPrefix\(|hasSuffix\(|\.contains\(|\bcase\s")
ALLOWED = (
    "String(localized:",
    "Trace.log",
    "comment:",
    "// not-user-facing",
    "systemImage:",
    "forResource:",
    "withExtension:",
    "rawValue",
    "Text(verbatim:",
)
# Identifiers, not prose: flags, event names, paths, format keys.
NOT_PROSE = re.compile(r'^"(--|/|\w+[./_]\w|[a-z_]+)"$')


def looks_like_prose(literal: str) -> bool:
    if NOT_PROSE.match(literal):
        return False
    # Code fragments, not sentences: the regex can straddle two literals on one line.
    if any(token in literal for token in ("(", ")", "??")):
        return False
    inner = literal.strip('"')
    # A literal made only of interpolations and separators is assembled from parts that were
    # themselves localized.
    without_values = re.sub(r"\\\([^)]*\)", "", inner).strip(" ·:()-")
    if not without_values:
        return False
    return " " in inner or inner.endswith((".", "…", "?", "!")) or inner[:1].isupper()


def main() -> int:
    findings = []
    for path in sorted(ROOT.rglob("*.swift")):
        for number, line in enumerate(path.read_text().splitlines(), 1):
            stripped = line.strip()
            if stripped.startswith(("//", "///", "*")):
                continue
            if any(token in line for token in ALLOWED):
                continue
            if not SINK.search(line) or COMPARISON.search(line):
                continue
            # Collapse interpolations first, so `"a \(x) b"` is examined as one literal.
            collapsed = re.sub(r'\\\([^()"]*(?:\([^()]*\)[^()"]*)*\)', "\u0001", line)
            for literal in LITERAL.findall(collapsed):
                if looks_like_prose(literal.replace("\u0001", "\\(…)")):
                    findings.append((path.relative_to(ROOT.parent), number, literal))

    for path, number, literal in findings:
        print(f"{path}:{number}: not localized: {literal}")
    if findings:
        print(f"\n{len(findings)} string(s) reach the user without String(localized:).")
        return 1
    print("every user-facing string in the sinks this checks is localized")
    return 0


if __name__ == "__main__":
    sys.exit(main())
