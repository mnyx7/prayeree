#!/usr/bin/env python3
"""Validate all supported app/widget localizations, optionally against Xcode extraction.

Run: python3 scripts/check_localizations.py [--derived-data /path/to/DerivedData]
Build with SWIFT_EMIT_LOC_STRINGS=YES before checking extracted strings.
"""
import argparse
import json
import re
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
LANGUAGES = {"en", "ar", "ru", "az"}
FORMAT = re.compile(r"%(?:(\d+)\$)?(lld|llu|ld|lu|@|d|u|f)")
PLURALS = {"en": {"one", "other"}, "ar": {"zero", "one", "two", "few", "many", "other"},
           "ru": {"one", "few", "many", "other"}, "az": {"one", "other"}}


def units(value, path=()):
    if "stringUnit" in value:
        yield path, value["stringUnit"]
    for key, child in value.items():
        if isinstance(child, dict):
            yield from units(child, path + (key,))


def arguments(text):
    return {int(match[1] or index): match[2]
            for index, match in enumerate(FORMAT.finditer(text), 1)}


def check(derived_data=None):
    errors = []
    project = (ROOT / "IslamicApp/IslamicApp.xcodeproj/project.pbxproj").read_text()
    regions = re.search(r"knownRegions = \((.*?)\);", project, re.S)
    registered = {item.strip().strip('"') for item in regions[1].split(",") if item.strip()} - {"Base"}
    if registered != LANGUAGES:
        errors.append(f"Project languages {sorted(registered)} differ from audited languages {sorted(LANGUAGES)}")
    catalogs = {}
    for path in sorted((ROOT / "IslamicApp").rglob("*.xcstrings")):
        data = json.loads(path.read_text())
        catalogs[path] = data["strings"]
        for key, entry in data["strings"].items():
            label = f"{path.relative_to(ROOT)}: {key}"
            localizations = entry.get("localizations", {})
            missing = LANGUAGES - localizations.keys()
            if missing:
                errors.append(f"{label}: missing {', '.join(sorted(missing))}")
                continue
            english = list(units(localizations["en"]))
            if not english:
                errors.append(f"{label}: missing English text")
                continue
            expected = arguments(english[0][1]["value"])
            for language in LANGUAGES:
                localization = localizations[language]
                plural = localization.get("variations", {}).get("plural")
                if plural is not None and not PLURALS[language] <= plural.keys():
                    errors.append(f"{label}/{language}: incomplete plural forms")
                translated = list(units(localization))
                if not translated:
                    errors.append(f"{label}/{language}: no translations")
                for variation, unit in translated:
                    text = unit.get("value", "")
                    if not text.strip() or unit.get("state") != "translated":
                        errors.append(f"{label}/{language}: empty or unfinished translation")
                    actual = arguments(text)
                    # Arabic zero/one/two spell out the count naturally. They may
                    # omit its numeric placeholder but must preserve other arguments.
                    if language == "ar" and variation and variation[-1] in {"zero", "one", "two"}:
                        valid = all(actual.get(i) == kind for i, kind in expected.items() if kind == "@")
                        valid &= all(expected.get(i) == kind for i, kind in actual.items())
                    else:
                        valid = actual == expected
                    if not valid:
                        errors.append(f"{label}/{language}: format arguments do not match English")
                    if key in {"Islamic Companion", "settings.about_app_name"} and text != "Islamic Companion":
                        errors.append(f"{label}/{language}: brand name must stay Islamic Companion")
                    if key in {"settings.privacy_policy_body", "settings.support_body"}:
                        links = re.findall(r"\]\(([^)]+)\)", text)
                        source_links = re.findall(r"\]\(([^)]+)\)", english[0][1]["value"])
                        if sorted(links) != sorted(source_links):
                            errors.append(f"{label}/{language}: document links differ from English")
        print(f"{path.relative_to(ROOT)}: {len(data['strings'])} keys checked")

    if derived_data:
        extracted = 0
        for path in Path(derived_data).rglob("*.stringsdata"):
            target = next((part for part in reversed(path.parts) if part.endswith(".build")), None)
            if target == "IslamicAppWidgets.build":
                folder = ROOT / "IslamicApp/Widgets"
            elif target == "IslamicApp.build":
                folder = ROOT / "IslamicApp/Resources"
            else:
                continue
            data = json.loads(path.read_text())
            extracted += 1
            for table, entries in data.get("tables", {}).items():
                catalog = catalogs.get(folder / f"{table}.xcstrings", {})
                for entry in entries:
                    if entry["key"] not in catalog:
                        errors.append(f"{data['source']}: uncataloged string {entry['key']!r}")
        if not extracted:
            errors.append("No app/widget .stringsdata files found; build with SWIFT_EMIT_LOC_STRINGS=YES")
        print(f"Checked {extracted} compiler extraction files")
    for error in sorted(set(errors)):
        print(f"ERROR: {error}")
    if errors:
        raise SystemExit(1)
    print("All English, Arabic, Russian, and Azerbaijani translations passed.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--derived-data", type=Path)
    check(parser.parse_args().derived_data)
