#!/usr/bin/env python3
"""Generates ReelMemento/Resources/Localizable.xcstrings from compiler-extracted keys.

Keys come from the `.stringsdata` files the Swift compiler emits (SWIFT_EMIT_LOC_STRINGS=YES),
so format specifiers (%lld, %@) are exactly what the runtime looks up. Traditional Chinese
translations live in Scripts/translations.zh-Hant.json. The script fails if any key has no
translation, so untranslated UI cannot ship silently.

Usage: Scripts/gen_xcstrings.py <DerivedData path>
"""
import glob
import json
import os
import sys

root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
dd = sys.argv[1] if len(sys.argv) > 1 else os.path.join(root, "build/DD")
pattern = os.path.join(dd, "Build/Intermediates.noindex/ReelMemento.build/*-iphone*/ReelMemento.build/Objects-normal/*/*.stringsdata")
files = glob.glob(pattern)
if not files:
    sys.exit(f"No .stringsdata under {dd}; build the app first.")

keys = set()
for f in files:
    for table, entries in json.load(open(f))["tables"].items():
        if table == "Localizable":
            keys.update(e["key"] for e in entries)

translations = json.load(open(os.path.join(root, "Scripts/translations.zh-Hant.json"), encoding="utf-8"))
missing = sorted(k for k in keys if k not in translations)
if missing:
    print("Missing zh-Hant translations:", file=sys.stderr)
    for k in missing:
        print(f"  {json.dumps(k, ensure_ascii=False)}: \"\",", file=sys.stderr)
    sys.exit(1)
unused = sorted(k for k in translations if k not in keys)

catalog = {"sourceLanguage": "en", "version": "1.0", "strings": {}}
for k in sorted(keys):
    catalog["strings"][k] = {
        "extractionState": "manual",
        "localizations": {
            "en": {"stringUnit": {"state": "translated", "value": k}},
            "zh-Hant": {"stringUnit": {"state": "translated", "value": translations[k]}},
        },
    }
out = os.path.join(root, "ReelMemento/Resources/Localizable.xcstrings")
with open(out, "w", encoding="utf-8") as fh:
    json.dump(catalog, fh, ensure_ascii=False, indent=2, sort_keys=True)
    fh.write("\n")
print(f"Wrote {len(keys)} keys to {out}" + (f" ({len(unused)} unused translations ignored)" if unused else ""))
