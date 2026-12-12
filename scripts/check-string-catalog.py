#!/usr/bin/env python3
# SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
# Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
"""Every string the app shows must be in ntfy/Localization/Localizable.xcstrings.

A command-line build doesn't add new `String(localized:)` keys to the catalog (Xcode's editor does), so a string
written outside Xcode shows in English in every language until someone adds it. LocalizationTests checks that every
catalog entry is translated; this checks the other half, that the code's strings are in the catalog. In 1.40 it
found the invitation card's 17 strings (Join, Dismiss, Joined on another device...) missing.

It reads `String(localized: "...")`, `Text("...")`, `Button("...")` and `Label("...")` literals in the app, NSE and
Share extension. An interpolation `\\(...)` matches any of %@, %lld, %d, %f or their positional forms. Strings with
no letters ("+3") are skipped.

Usage: python3 scripts/check-string-catalog.py   (exit 1 and a list when a string is missing)
"""
import itertools
import json
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
CATALOG = ROOT / "ntfy/Localization/Localizable.xcstrings"
SOURCES = ("ntfy", "ntfyNSE", "ntfyShare")
OPENERS = re.compile(r'(?:String\(localized:|\bText\(|\bButton\(|\bLabel\()\s*"')
HOLE = "\x00"
FORMATS = ("%@", "%lld", "%d", "%f")


def literals(text):
    """The string literal after each opener, with each interpolation replaced by HOLE."""
    for match in OPENERS.finditer(text):
        i, out = match.end(), []
        while i < len(text):
            c = text[i]
            if c == "\\" and text[i + 1] == "(":
                depth, j = 1, i + 2
                while depth and j < len(text):
                    if text[j] == "(":
                        depth += 1
                    elif text[j] == ")":
                        depth -= 1
                    elif text[j] == '"':
                        j += 1
                        while text[j] != '"':
                            j += 2 if text[j] == "\\" else 1
                    j += 1
                out.append(HOLE)
                i = j
                continue
            if c == "\\":
                out.append(text[i:i + 2])
                i += 2
                continue
            if c == '"':
                break
            out.append(c)
            i += 1
        yield "".join(out)


def unescape(key):
    key = re.sub(r"\\u\{([0-9A-Fa-f]+)\}", lambda m: chr(int(m.group(1), 16)), key)
    return key.replace('\\"', '"').replace("\\n", "\n").replace("\\t", "\t").replace("\\\\", "\\")


def candidates(key):
    parts = key.split(HOLE)
    holes = len(parts) - 1
    for combo in itertools.product(FORMATS, repeat=holes):
        plain, positional = parts[0], parts[0]
        for n, (fmt, rest) in enumerate(zip(combo, parts[1:]), start=1):
            plain += fmt + rest
            positional += f"%{n}${fmt[1:]}" + rest
        for c in (plain, positional):
            yield c
            # A literal % next to a format (e.g. "Downloading \(n)%") is %% in the catalog.
            yield c.replace("%", "%%").replace("%%@", "%@").replace("%%lld", "%lld").replace("%%d", "%d") \
                   .replace("%%f", "%f").replace("%%1$", "%1$").replace("%%2$", "%2$").replace("%%3$", "%3$")


def main():
    keys = set(json.loads(CATALOG.read_text(encoding="utf-8"))["strings"])
    files = subprocess.run(["git", "ls-files", "--", *(f"{s}/*.swift" for s in SOURCES)],
                           cwd=ROOT, capture_output=True, text=True, check=True).stdout.split()
    missing = []
    for name in files:
        for raw in literals((ROOT / name).read_text(encoding="utf-8")):
            key = unescape(raw)
            if not re.search(r"[A-Za-z]", key.replace(HOLE, "")):
                continue
            if HOLE not in key:
                found = key in keys
            else:
                found = any(c in keys for c in candidates(key)) if key.count(HOLE) <= 4 else True
            if not found:
                missing.append((name, key.replace(HOLE, "%@")))
    for name, key in missing:
        print(f"{name}: not in Localizable.xcstrings: {key!r}")
    if missing:
        print(f"\n{len(missing)} string(s) would show in English in every language. Add each to the catalog with "
              "all seven languages (en, de, es, fr, it, nl, pl).")
        return 1
    print(f"OK: every string in {len(files)} files is in the catalog.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
