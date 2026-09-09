#!/usr/bin/env bash
#
# i18n integrity checker for the macOS app's localization catalogs
# (Localizable.strings + Localizable.stringsdict).
#
# Runs six checks and exits non-zero if any fails:
#   1. en/ja key parity      — both locales define exactly the same key set, and
#                              define each key in the *same* catalog (a key that
#                              is .stringsdict in en but .strings in ja escapes
#                              every value comparison below).
#   2. duplicate keys        — no key is defined twice within one catalog, and
#                              no key is defined in both catalogs of a locale
#                              (the .stringsdict would silently shadow it).
#   3. format specifier match — each key's printf specifiers (%@, %lld, %1$@,
#                               %.1f, %%, %2$#@var@, …) agree between en and ja,
#                               for the plural variants too.
#   4. key references         — every key referenced from Swift via
#                               `L10n.string("…")` exists in the catalogs
#                               (undefined keys), and every catalog key is
#                               referenced at least once (unused keys).
#   5. stringsdict structure  — every `%#@var@` in a format has a matching
#                               variable dict (and vice versa), each variable
#                               declares its spec/value type and an `other`
#                               case, and English plurals also define `one`.
#   6. argument shape         — within one entry the specifiers are consistently
#                               positional or not, positional indices run 1…N
#                               without gaps, every plural case of a variable
#                               consumes the same arguments, and N matches the
#                               number of arguments the `L10n` accessor passes.
#
# Why: the catalogs and the typed `L10n` accessors are maintained by hand, so a
# typo, a missing ja translation, or a specifier mismatch (which crashes
# String(format:) at runtime) would otherwise slip through. Run this before
# merging any i18n change. The conventions themselves are documented in
# local-model-wrangler/Utilities/L10n.swift and in each catalog's header.
#
# Usage: ./scripts/check-i18n.sh   (run from anywhere; resolves repo root)

set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
en="$repo_root/Resources/en.lproj/Localizable.strings"
ja="$repo_root/Resources/ja.lproj/Localizable.strings"
en_dict="$repo_root/Resources/en.lproj/Localizable.stringsdict"
ja_dict="$repo_root/Resources/ja.lproj/Localizable.stringsdict"
l10n="$repo_root/local-model-wrangler/Utilities/L10n.swift"

for f in "$en" "$ja" "$en_dict" "$ja_dict" "$l10n"; do
    if [[ ! -f "$f" ]]; then
        echo "✘ missing file: $f" >&2
        exit 2
    fi
done

# All heavy lifting is in one python pass so the parsing (quoted keys, escaped
# values, positional specifiers, plist plurals) stays robust. The shell wrapper
# just locates files and surfaces the exit code.
python3 - "$en" "$ja" "$en_dict" "$ja_dict" "$l10n" <<'PY'
import plistlib
import re
import sys

en_path, ja_path, en_dict_path, ja_dict_path, l10n_path = sys.argv[1:6]

# Match a top-level entry:  "key.name" = "value";
ENTRY = re.compile(r'^\s*"((?:[^"\\]|\\.)*)"\s*=\s*"((?:[^"\\]|\\.)*)"\s*;')
# printf-style conversion specs, including positional (%1$@), plural variable
# references (%2$#@files@) and literal %%.
SPEC = re.compile(r'%%|%\d+\$[-+ 0#]*\d*(?:\.\d+)?[@a-zA-Z]+|%[-+ 0#]*\d*(?:\.\d+)?[@a-zA-Z]+')
# A plural variable reference inside NSStringLocalizedFormatKey.
VARREF = re.compile(r'%(?:\d+\$)?#@([^@]+)@')
# The leading "%3$" of a positional specifier.
POSITIONAL = re.compile(r'^%(\d+)\$')

FORMAT_KEY = "NSStringLocalizedFormatKey"
SPEC_TYPE_KEY = "NSStringFormatSpecTypeKey"
VALUE_TYPE_KEY = "NSStringFormatValueTypeKey"
# Everything in a variable dict that isn't metadata is a plural category.
META_KEYS = {SPEC_TYPE_KEY, VALUE_TYPE_KEY}


def parse_strings(path):
    """Return (ordered list of keys, {key: value})."""
    keys, values = [], {}
    with open(path, encoding="utf-8") as fh:
        for line in fh:
            m = ENTRY.match(line)
            if m:
                keys.append(m.group(1))
                values[m.group(1)] = m.group(2)
    return keys, values


def parse_stringsdict(path):
    """Return {key: entry dict} for a .stringsdict plist."""
    with open(path, "rb") as fh:
        return plistlib.load(fh)


def variants(entry):
    """{variable name: {category: string}} for one .stringsdict entry."""
    out = {}
    for name, var in entry.items():
        if name == FORMAT_KEY or not isinstance(var, dict):
            continue
        out[name] = {k: v for k, v in var.items() if k not in META_KEYS}
    return out


def classify(text):
    """(positional indices, plain spec count, variable-reference count).

    "Plain" means a specifier that consumes the next argument implicitly, so
    mixing it with positional ones in the same entry makes the argument order
    depend on evaluation order — always a bug.
    """
    positions, plain, varrefs = set(), 0, 0
    for token in SPEC.findall(text):
        if token == "%%":
            continue
        if "#@" in token:
            varrefs += 1
        m = POSITIONAL.match(token)
        if m:
            positions.add(int(m.group(1)))
        elif "#@" not in token:
            plain += 1
    return positions, plain, varrefs


def dict_texts(entry):
    """The format string plus every plural case string of an entry."""
    texts = [entry.get(FORMAT_KEY, "")]
    for cases in variants(entry).values():
        texts.extend(cases.values())
    return texts


def dict_specs(entry):
    """All specifiers of an entry: the format's, plus each variable's cases.

    Returned as {"": [...format specs...], var: [...case specs...]} so a
    mismatch points at the exact variable instead of one flat blob.
    """
    specs = {"": sorted(SPEC.findall(entry.get(FORMAT_KEY, "")))}
    for name, cases in variants(entry).items():
        found = set()
        for value in cases.values():
            found.update(SPEC.findall(value))
        specs[name] = sorted(found)
    return specs


def arity(text_or_entry):
    """How many arguments a catalog value consumes.

    Positional entries are sized by their highest index. Non-positional ones
    count each specifier once — including each `%#@var@`, because a variable's
    plural cases re-use the single argument the reference consumed.
    """
    if isinstance(text_or_entry, dict):
        texts = dict_texts(text_or_entry)
        positions = set()
        for text in texts:
            positions |= classify(text)[0]
        if positions:
            return max(positions)
        # Only the format consumes arguments; the cases restate the same one.
        _, plain, varrefs = classify(text_or_entry.get(FORMAT_KEY, ""))
        return plain + varrefs
    positions, plain, varrefs = classify(text_or_entry)
    return max(positions) if positions else plain + varrefs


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


def accessor_arities(path):
    """{key: argument count} from each `string("key", a, b)` call in L10n.swift.

    Mismatches here are the crashing kind: `String(format:)` reads an argument
    the caller never passed.
    """
    source = "".join(
        line for line in open(path, encoding="utf-8")
        if not line.lstrip().startswith("//")
    )
    out = {}
    for m in re.finditer(r'\bstring\(\s*"([^"]+)"', source):
        key = m.group(1)
        # Walk to the matching ")" so nested calls like Int64(count) stay intact.
        depth, args, i = 0, 1, source.index("(", m.start())
        start = i
        for i in range(start, len(source)):
            char = source[i]
            if char == "(":
                depth += 1
            elif char == ")":
                depth -= 1
                if depth == 0:
                    break
            elif char == "," and depth == 1:
                args += 1
        out[key] = args - 1  # the key itself isn't a format argument
    return out


en_keys, en_vals = parse_strings(en_path)
ja_keys, ja_vals = parse_strings(ja_path)
en_dict = parse_stringsdict(en_dict_path)
ja_dict = parse_stringsdict(ja_dict_path)

en_set, ja_set = set(en_keys), set(ja_keys)
en_dict_set, ja_dict_set = set(en_dict), set(ja_dict)
en_all, ja_all = en_set | en_dict_set, ja_set | ja_dict_set

failures = []

# 1a. a key must live in the same catalog in both locales, otherwise it falls
# between the .strings comparison and the .stringsdict one and is never checked.
crossed = sorted((en_set & ja_dict_set) | (en_dict_set & ja_set))
if crossed:
    failures.append("keys stored in different catalogs per locale "
                    "(both locales must use .strings, or both .stringsdict):\n"
                    + "\n".join(
                        f"    {k}: en={'stringsdict' if k in en_dict_set else 'strings'}"
                        f" ja={'stringsdict' if k in ja_dict_set else 'strings'}"
                        for k in crossed))

# 1b. key parity, per catalog
for kind, en_side, ja_side in (("strings", en_set, ja_set),
                               ("stringsdict", en_dict_set, ja_dict_set)):
    only_en = sorted(en_side - ja_side - set(crossed))
    only_ja = sorted(ja_side - en_side - set(crossed))
    if only_en or only_ja:
        msg = [f"key parity mismatch in .{kind}:"]
        msg += [f"    only in en: {k}" for k in only_en]
        msg += [f"    only in ja: {k}" for k in only_ja]
        failures.append("\n".join(msg))

# 2a. duplicates within one .strings catalog
for name, keys in (("en", en_keys), ("ja", ja_keys)):
    seen, dupes = set(), []
    for k in keys:
        if k in seen:
            dupes.append(k)
        seen.add(k)
    if dupes:
        failures.append(f"duplicate keys in {name}: {', '.join(sorted(set(dupes)))}")

# 2b. a key must live in exactly one catalog per locale: the .stringsdict wins at
# runtime, so a leftover .strings entry is dead text that silently drifts.
for name, strings_set, dict_set in (("en", en_set, en_dict_set), ("ja", ja_set, ja_dict_set)):
    shadowed = sorted(strings_set & dict_set)
    if shadowed:
        failures.append(f"keys defined in both {name} .strings and .stringsdict "
                        f"(the .stringsdict shadows the .strings entry):\n"
                        + "\n".join(f"    {k}" for k in shadowed))

# 3a. format specifier match for plain .strings keys present in both locales
spec_mismatches = []
for k in sorted(en_set & ja_set):
    en_spec = sorted(SPEC.findall(en_vals[k]))
    ja_spec = sorted(SPEC.findall(ja_vals[k]))
    if en_spec != ja_spec:
        spec_mismatches.append(f"    {k}: en={en_spec} ja={ja_spec}")

# 3b. …and for .stringsdict keys, format and plural cases alike
for k in sorted(en_dict_set & ja_dict_set):
    en_spec, ja_spec = dict_specs(en_dict[k]), dict_specs(ja_dict[k])
    if set(en_spec) != set(ja_spec):
        spec_mismatches.append(f"    {k}: variables en={sorted(en_spec)} ja={sorted(ja_spec)}")
        continue
    for var in sorted(en_spec):
        if en_spec[var] != ja_spec[var]:
            where = "format" if var == "" else f"variable '{var}'"
            spec_mismatches.append(f"    {k} ({where}): en={en_spec[var]} ja={ja_spec[var]}")
if spec_mismatches:
    failures.append("format specifier mismatch (en vs ja):\n" + "\n".join(spec_mismatches))

# 4. references: undefined (referenced but not defined) / unused (defined but not referenced)
refs = referenced_keys(l10n_path)
undefined = sorted(refs - en_all)
unused = sorted(en_all - refs)
if undefined:
    failures.append("keys referenced in L10n.swift but missing from the catalogs:\n"
                    + "\n".join(f"    {k}" for k in undefined))
if unused:
    failures.append("keys defined in the catalogs but never referenced from L10n.swift:\n"
                    + "\n".join(f"    {k}" for k in unused))

# 5. stringsdict structure
structure = []
for locale, entries in (("en", en_dict), ("ja", ja_dict)):
    for k in sorted(entries):
        entry = entries[k]
        fmt = entry.get(FORMAT_KEY)
        if not isinstance(fmt, str):
            structure.append(f"    {locale} {k}: missing {FORMAT_KEY}")
            continue
        referenced = set(VARREF.findall(fmt))
        defined = set(variants(entry))
        for name in sorted(referenced - defined):
            structure.append(f"    {locale} {k}: format references '{name}' but no such variable dict")
        for name in sorted(defined - referenced):
            structure.append(f"    {locale} {k}: variable '{name}' is never referenced from the format")
        for name in sorted(referenced & defined):
            var = entry[name]
            for meta in (SPEC_TYPE_KEY, VALUE_TYPE_KEY):
                if meta not in var:
                    structure.append(f"    {locale} {k}: variable '{name}' is missing {meta}")
            if "other" not in var:
                structure.append(f"    {locale} {k}: variable '{name}' is missing the 'other' case")
            # English needs a singular; Japanese has a single plural category.
            if locale == "en" and var.get(SPEC_TYPE_KEY) == "NSStringPluralRuleType" and "one" not in var:
                structure.append(f"    {locale} {k}: variable '{name}' is missing the 'one' case")
if structure:
    failures.append("stringsdict structure problems:\n" + "\n".join(structure))

# 6. argument shape, per locale and against the L10n accessors
shape = []
accessors = accessor_arities(l10n_path)


def check_shape(locale, key, texts, label=""):
    """Positional/plain consistency and 1…N contiguity over one entry's texts."""
    positions, plain = set(), 0
    for text in texts:
        pos, count, _ = classify(text)
        positions |= pos
        plain += count
    where = f"{locale} {key}{label}"
    if positions and plain:
        shape.append(f"    {where}: mixes positional (%1$…) and plain (%…) specifiers")
    if positions and sorted(positions) != list(range(1, max(positions) + 1)):
        shape.append(f"    {where}: positional arguments are not 1…N without gaps "
                     f"(uses {sorted(positions)})")


for locale, values in (("en", en_vals), ("ja", ja_vals)):
    for k in sorted(values):
        check_shape(locale, k, [values[k]])

for locale, entries in (("en", en_dict), ("ja", ja_dict)):
    for k in sorted(entries):
        entry = entries[k]
        check_shape(locale, k, dict_texts(entry))
        # Every plural case of one variable must consume the same arguments;
        # otherwise the singular and plural forms disagree on argument order.
        for name, cases in variants(entry).items():
            shapes = {case: sorted(SPEC.findall(text)) for case, text in cases.items()}
            distinct = {tuple(v) for v in shapes.values()}
            if len(distinct) > 1:
                detail = ", ".join(f"{case}={spec}" for case, spec in sorted(shapes.items()))
                shape.append(f"    {locale} {k}: plural cases of '{name}' use different "
                             f"specifiers ({detail})")

# en is the source of truth for how many arguments a key takes.
for k in sorted(en_all & set(accessors)):
    expected = arity(en_dict[k] if k in en_dict_set else en_vals[k])
    passed = accessors[k]
    if expected != passed:
        shape.append(f"    {k}: catalog takes {expected} argument(s) but L10n passes {passed}")
if shape:
    failures.append("argument shape problems:\n" + "\n".join(shape))

if failures:
    print("✘ i18n check FAILED\n")
    print("\n\n".join(failures))
    sys.exit(1)

print(f"✔ i18n check passed — {len(en_keys)} .strings keys + {len(en_dict)} .stringsdict keys, "
      f"en/ja in parity, specifiers consistent, all keys referenced.")
PY
