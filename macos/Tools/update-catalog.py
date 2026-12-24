#!/usr/bin/env python3
"""Keep DriveSync/Localizable.xcstrings in step with the strings in the code.

Run a build first so the compiler writes .stringsdata, then:

    python3 Tools/update-catalog.py [--derived-data build/DerivedData]

It reports keys that are in the code but not in the catalog (add translations for those),
keys in the catalog that no code references any more (safe to delete), and any language
whose translation has a different number of %@ / %lld placeholders than the English key.
With --prune it also removes the stale entries. Translations already in the catalog are
never touched.
"""
import argparse
import glob
import json
import os
import re
import sys

LANGS = ["de", "es", "fr", "it", "ja", "ko", "pt-BR", "ro", "sv", "zh-Hans"]
CATALOG = "DriveSync/Localizable.xcstrings"
SPECIFIER = re.compile(r"%(?:\d+\$)?(?:@|lld|ld|d)")


def extracted_keys(derived_data):
    """Every key the Swift compiler found, mapped to the comments of its call sites.

    A string used in several places has a comment per place, and the catalog keeps all of them
    on their own lines; dropping the ones this build did not re-extract would quietly strip a
    translator's context.
    """
    found = {}
    stale = []
    pattern = os.path.join(derived_data, "**", "DriveSync.build", "**", "*.stringsdata")
    files = glob.glob(pattern, recursive=True)
    if not files:
        sys.exit(f"no .stringsdata under {derived_data}; build the app first")
    for path in files:
        with open(path) as handle:
            data = json.load(handle)
        # Incremental builds leave .stringsdata behind for sources that were deleted or have
        # changed since; reading those asks for keys the code no longer has.
        source = data.get("source")
        if source:
            if not os.path.exists(source):
                continue
            if os.path.getmtime(source) > os.path.getmtime(path):
                stale.append(os.path.basename(source))
                continue
        for table, items in (data.get("tables") or {}).items():
            if table != "Localizable":
                continue
            for item in items:
                key = item["key"]
                comment = item.get("comment") or ""
                lines = found.setdefault(key, [])
                if comment and comment not in lines:
                    lines.append(comment)
    if stale:
        print(f"note: ignoring stale extraction for {len(set(stale))} source(s); build again for a full check")
    return found


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--derived-data", default="build/DerivedData")
    parser.add_argument("--prune", action="store_true", help="delete catalog entries no code uses")
    args = parser.parse_args()

    keys = extracted_keys(args.derived_data)
    with open(CATALOG) as handle:
        catalog = json.load(handle)
    strings = catalog["strings"]

    missing_keys = [k for k in sorted(keys) if k not in strings]
    stale = [k for k in sorted(strings) if k not in keys]

    incomplete = {}
    placeholder_problems = []
    for key, entry in strings.items():
        if entry.get("shouldTranslate") is False:
            continue
        locs = entry.get("localizations", {})
        for lang in LANGS:
            if lang not in locs:
                incomplete.setdefault(lang, []).append(key)
                continue
            unit = locs[lang]
            # A string whose plural belongs to one of several arguments carries a substitution:
            # the sentence names it with %#@…@ and the variations live under it. Count the
            # substitution as the argument it stands for.
            substitutions = unit.get("substitutions", {})
            values = []
            if "stringUnit" in unit:
                sentence = unit["stringUnit"]["value"]
                for name in substitutions:
                    sentence = sentence.replace(f"%#@{name}@", "%@").replace(f"%1$#@{name}@", "%@")
                values.append(sentence)
            for form in unit.get("variations", {}).get("plural", {}).values():
                values.append(form["stringUnit"]["value"])
            for value in values:
                if len(SPECIFIER.findall(value)) != len(SPECIFIER.findall(key)):
                    placeholder_problems.append(f"{lang}: {key!r} -> {value!r}")

    # Comments follow the code, but only ever grow here: an incremental build re-extracts a
    # subset of the sources, so a comment already in the catalog may belong to a call site this
    # run never saw.
    for key, comments in keys.items():
        if key not in strings:
            continue
        merged = [line for line in (strings[key].get("comment") or "").split("\n") if line]
        for line in comments:
            if line not in merged:
                merged.append(line)
        if merged:
            strings[key]["comment"] = "\n".join(merged)

    if args.prune and stale:
        for key in stale:
            del strings[key]

    # Written the way Xcode writes it — a space before the colon, the key order the file already
    # has, no trailing newline — so editing the catalog here and opening it in Xcode do not
    # reformat each other's work into a whole-file diff. New keys land at the end until Xcode
    # folds them into its own ordering.
    with open(CATALOG, "w") as handle:
        json.dump(catalog, handle, ensure_ascii=False, indent=2, separators=(",", " : "))

    print(f"code: {len(keys)} keys | catalog: {len(strings)} keys")
    if missing_keys:
        print(f"\nnot in the catalog yet ({len(missing_keys)}): add translations for these")
        for key in missing_keys:
            print(f"  {key!r}")
    if stale:
        print(f"\nno longer used ({len(stale)}){' — pruned' if args.prune else ', re-run with --prune'}")
        for key in stale:
            print(f"  {key!r}")
    for lang, entries in sorted(incomplete.items()):
        print(f"\n{lang} is missing {len(entries)} translations, e.g. {entries[:3]}")
    for problem in placeholder_problems:
        print(f"placeholder mismatch: {problem}")
    if missing_keys or incomplete or placeholder_problems:
        sys.exit(1)


if __name__ == "__main__":
    main()
