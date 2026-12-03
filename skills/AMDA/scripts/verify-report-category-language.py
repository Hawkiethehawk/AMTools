"""Check report display names without changing canonical source categories."""
import argparse
import html
import json
import re
from pathlib import Path
import xml.etree.ElementTree as ET
from report_categories import CATEGORY_DISPLAY_NAMES

def validate_language(content, chart_contents=()):
    root = ET.fromstring("<root>" + content + "</root>")
    prose = "".join(root.itertext())
    errors = []
    for canonical, translated in CATEGORY_DISPLAY_NAMES.items():
        if canonical != translated and canonical in html.unescape(prose):
            errors.append("Report still uses an English category label")
        if translated not in prose:
            errors.append("Report is missing a Chinese category label")
    for chart in chart_contents:
        text = "".join(ET.fromstring(chart).itertext())
        if any(en != zh and en in text for en, zh in CATEGORY_DISPLAY_NAMES.items()):
            errors.append("Chart still uses an English category label")
    return errors

def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--document", required=True)
    parser.add_argument("--charts-dir")
    args = parser.parse_args()
    content = Path(args.document).read_text(encoding="utf-8-sig")
    if content.lstrip().startswith("{"):
        content = json.loads(content)["data"]["document"]["content"]
    charts = [p.read_text(encoding="utf-8") for p in Path(args.charts_dir).glob("0[1-5]-*.svg")] if args.charts_dir else []
    errors = validate_language(content, charts)
    if errors:
        print("REPORT_CATEGORY_LANGUAGE: FAIL")
        for error in sorted(set(errors)):
            print("- " + error)
        raise SystemExit(1)
    print("REPORT_CATEGORY_LANGUAGE: PASS")

if __name__ == "__main__":
    main()
