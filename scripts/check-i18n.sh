#!/usr/bin/env bash
#
# i18n integrity checker for the macOS app's Localizable.strings catalog.
#
# Runs four checks and exits non-zero if any fails:
#   1. en/ja key parity      — both catalogs define exactly the same key set.
#   2. duplicate keys        — no key is defined twice within one catalog.
#   3. format specifier match — each key's printf specifiers (%@, %lld, %1$@,
#                               %.1f, %%, …) agree between en and ja.
#   4. key references         — every key referenced from Swift via
#                               `L10n.string("…")` exists in the catalog
#                               (undefined keys), and every catalog key is
#                               referenced at least once (unused keys).
#
# Why: the catalog and the typed `L10n` accessors are maintained by hand, so a
# typo, a missing ja translation, or a specifier mismatch (which crashes
# String(format:) at runtime) would otherwise slip through. Run this before
# merging any i18n change. See CLAUDE.md for the localization conventions.
#
# Usage: ./scripts/check-i18n.sh   (run from anywhere; resolves repo root)

set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
en="$repo_root/Resources/en.lproj/Localizable.strings"
ja="$repo_root/Resources/ja.lproj/Localizable.strings"
l10n="$repo_root/local-model-wrangler/Utilities/L10n.swift"

for f in "$en" "$ja" "$l10n"; do
    if [[ ! -f "$f" ]]; then
        echo "✘ missing file: $f" >&2
        exit 2
    fi
done

# All heavy lifting is in one python pass so the parsing (quoted keys, escaped
# values, positional specifiers) stays robust. The shell wrapper just locates
# files and surfaces the exit code.
python3 - "$en" "$ja" "$l10n" <<'PY'
import re
import sys

en_path, ja_path, l10n_path = sys.argv[1], sys.argv[2], sys.argv[3]

# Match a top-level entry:  "key.name" = "value";
ENTRY = re.compile(r'^\s*"((?:[^"\\]|\\.)*)"\s*=\s*"((?:[^"\\]|\\.)*)"\s*;')
# printf-style conversion specs, including positional (%1$@) and literal %%.
SPEC = re.compile(r'%%|%\d+\$[-+ 0#]*\d*(?:\.\d+)?[@a-zA-Z]+|%[-+ 0#]*\d*(?:\.\d+)?[@a-zA-Z]+')


def parse(path):
    """Return (ordered list of keys, {key: value})."""
    keys, values = [], {}
    with open(path, encoding="utf-8") as fh:
        for line in fh:
            m = ENTRY.match(line)
            if m:
                keys.append(m.group(1))
                values[m.group(1)] = m.group(2)
    return keys, values


def referenced_keys(path):
    """Keys passed to L10n.string("…"), excluding comment lines."""
    found = set()
    with open(path, encoding="utf-8") as fh:
        for line in fh:
            if line.lstrip().startswith("//"):
                continue
            for m in re.finditer(r'\bstring\(\s*"([^"]+)"', line):
                found.add(m.group(1))
    return found


en_keys, en_vals = parse(en_path)
ja_keys, ja_vals = parse(ja_path)
en_set, ja_set = set(en_keys), set(ja_keys)

failures = []

# 1. key parity
only_en = sorted(en_set - ja_set)
only_ja = sorted(ja_set - en_set)
if only_en or only_ja:
    msg = ["key parity mismatch:"]
    msg += [f"    only in en: {k}" for k in only_en]
    msg += [f"    only in ja: {k}" for k in only_ja]
    failures.append("\n".join(msg))

# 2. duplicates
for name, keys in (("en", en_keys), ("ja", ja_keys)):
    seen, dupes = set(), []
    for k in keys:
        if k in seen:
            dupes.append(k)
        seen.add(k)
    if dupes:
        failures.append(f"duplicate keys in {name}: {', '.join(sorted(set(dupes)))}")

# 3. format specifier match (only for keys present in both)
spec_mismatches = []
for k in sorted(en_set & ja_set):
    en_spec = sorted(SPEC.findall(en_vals[k]))
    ja_spec = sorted(SPEC.findall(ja_vals[k]))
    if en_spec != ja_spec:
        spec_mismatches.append(f"    {k}: en={en_spec} ja={ja_spec}")
if spec_mismatches:
    failures.append("format specifier mismatch (en vs ja):\n" + "\n".join(spec_mismatches))

# 4. references: undefined (referenced but not defined) / unused (defined but not referenced)
refs = referenced_keys(l10n_path)
undefined = sorted(refs - en_set)
unused = sorted(en_set - refs)
if undefined:
    failures.append("keys referenced in L10n.swift but missing from the catalog:\n"
                    + "\n".join(f"    {k}" for k in undefined))
if unused:
    failures.append("keys defined in the catalog but never referenced from L10n.swift:\n"
                    + "\n".join(f"    {k}" for k in unused))

if failures:
    print("✘ i18n check FAILED\n")
    print("\n\n".join(failures))
    sys.exit(1)

print(f"✔ i18n check passed — {len(en_keys)} keys, en/ja in parity, "
      f"specifiers consistent, all keys referenced.")
PY
