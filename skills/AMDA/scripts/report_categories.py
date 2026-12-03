"""Report-only category names; collection keys and historical isolation stay canonical."""
import json
from pathlib import Path

CATEGORY_DISPLAY_NAMES = json.loads((Path(__file__).resolve().parents[1] / "references" / "category-display-names.json").read_text(encoding="utf-8"))

def display_category(value):
    return CATEGORY_DISPLAY_NAMES.get(value, value)

def translate_category_text(value):
    result = str(value)
    for canonical, translated in sorted(CATEGORY_DISPLAY_NAMES.items(), key=lambda item: len(item[0]), reverse=True):
        result = result.replace(canonical, translated)
    return result

def new_series_boundary(metadata):
    scope = metadata.get("category_scope") or {}
    labels = [item["label"] for item in scope.get("categories", []) if item.get("new_label")]
    observed = scope.get("first_observed_week") or {}
    dates = {observed.get(label) for label in labels}
    if len(labels) != 5 or len(dates) != 1 or None in dates:
        return None
    return {"labels": labels, "date": next(iter(dates))}
