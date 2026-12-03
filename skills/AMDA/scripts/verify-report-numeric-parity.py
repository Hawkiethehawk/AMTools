"""Check numeric parity from canonical analysis through charts and Demo tables."""

import argparse
import html
import json
import math
import re
import xml.etree.ElementTree as ET
from pathlib import Path

from trend_window import TREND_START, format_tick_dates, select_trend_window

def pct(value):
    return f"{float(value):.1f}%"


def chart_tokens(value):
    number = float(value)
    return {f"{number:.1f}%", f"{number:g}%"}


def close(label, actual, expected, errors, tolerance=0.11):
    if abs(float(actual) - float(expected)) > tolerance:
        errors.append(f"{label}: actual={actual}, expected={expected}")


def parse_tables(content):
    tables = []
    for table in re.findall(r"<table\b[^>]*>.*?</table>", content, re.S):
        body = re.search(r"<tbody>(.*?)</tbody>", table, re.S)
        if not body:
            continue
        rows = []
        for row in re.findall(r"<tr>(.*?)</tr>", body.group(1), re.S):
            cells = []
            for cell in re.findall(r"<td[^>]*>.*?<p[^>]*>(.*?)</p>.*?</td>", row, re.S):
                text = re.sub(r"<[^>]+>", " ", html.unescape(cell))
                cells.append(re.sub(r"\s+", " ", text).strip())
            rows.append(cells)
        tables.append(rows)
    return tables


def read_document_content(path):
    content = Path(path).read_text(encoding="utf-8")
    if content.lstrip().startswith("{"):
        payload = json.loads(content)
        content = payload.get("data", {}).get("document", {}).get("content", "")
    return str(content)


def numbers(text):
    return [float(value) for value in re.findall(r"(?<![A-Za-z])([+-]?\d+(?:\.\d+)?)%", text)]


def chart_text(path):
    root = ET.parse(path).getroot()
    return " ".join("".join(node.itertext()).strip() for node in root.iter() if node.tag.rsplit("}", 1)[-1] == "text")


def check_country_chart_geometry(report_data, path, errors):
    root = ET.parse(path).getroot()
    rects = [node for node in root.iter() if node.tag.rsplit("}", 1)[-1] == "rect"]
    for index, row in enumerate(report_data["categoryCountries"]["rows"]):
        target_y = 314.0 + index * 66.0
        actual = [float(node.get("width")) for node in rects if abs(float(node.get("y", "nan")) - target_y) < 0.01]
        shares = [float(item["share"]) for item in row["countries"]]
        other = float(row.get("other", max(0.0, 100.0 - sum(shares))))
        expected = [round(1200.0 * share / 100.0, 1) for share in shares]
        expected.append(round(1200.0 * other / 100.0, 1))
        if len(actual) != len(expected):
            errors.append(f"Chart 04-countries.svg row {row['name']} has {len(actual)} bars, expected {len(expected)}")
            continue
        for bar_index, (actual_width, expected_width) in enumerate(zip(actual, expected)):
            if not math.isclose(actual_width, expected_width, abs_tol=0.2):
                errors.append(f"Chart 04-countries.svg {row['name']} bar {bar_index}: width={actual_width}, expected={expected_width}")
        if not math.isclose(sum(actual), 1200.0, abs_tol=0.2):
            errors.append(f"Chart 04-countries.svg {row['name']} must fill 100% of the bar, got {sum(actual)}")


def percent_axis(root, defaults, errors, name):
    try:
        low = float(root.get("data-amda-axis-min", defaults[0]))
        high = float(root.get("data-amda-axis-max", defaults[1]))
    except (ValueError, TypeError):
        errors.append(f"Chart {name} has an invalid percentage axis")
        return None
    if not (math.isfinite(low) and math.isfinite(high) and 0 <= low < high <= 100):
        errors.append(f"Chart {name} percentage axis must satisfy 0 <= min < max <= 100")
        return None
    return low, high


def direct_main_children(root):
    groups = [node for node in root if node.tag.rsplit("}", 1)[-1] == "g"]
    return list(groups[1])


def translate(node):
    match = re.fullmatch(r"translate\(\s*([-+0-9.eE]+)[,\s]+([-+0-9.eE]+)\s*\)", node.get("transform", ""))
    return (float(match[1]), float(match[2])) if match else (0.0, 0.0)


def leaf_text(node):
    return "".join(part for text in node.iter() if text.tag.rsplit("}", 1)[-1] == "text" for part in text.itertext()).strip()


def check_trend_chart_geometry(report_data, path, errors):
    root = ET.parse(path).getroot()
    axis = percent_axis(root, (30, 65), errors, "02-trend.svg")
    if axis is None:
        return
    low, high = axis
    children = direct_main_children(root)
    trend = report_data["trend"]
    dates = trend["dates"]
    if len(dates) < 2:
        errors.append("Chart 02-trend.svg requires at least two dates")
        return
    if "windowStart" in trend:
        if leaf_text(children[0]) != "重点分组变化":
            errors.append("Chart 02-trend.svg title does not match the selected window")
        if leaf_text(children[1]) != trend["subtitle"]:
            errors.append("Chart 02-trend.svg subtitle does not match the selected window")
        date_nodes = [group for group in children if re.fullmatch(r"renderer-date-\d+", group.get("id", ""))]
        date_nodes.sort(key=lambda group: translate(group)[0])
        label_count = min(8, len(dates))
        indices = [math.floor(index * (len(dates) - 1) / (label_count - 1)) for index in range(label_count)]
        if len(date_nodes) != len(indices):
            errors.append("Chart 02-trend.svg date label count differs from source")
        else:
            for node, index in zip(date_nodes, indices):
                expected_x = 117.8232 + 1296 * index / (len(dates) - 1)
                if leaf_text(node) != dates[index] or not math.isclose(translate(node)[0], expected_x, abs_tol=0.02):
                    errors.append(f"Chart 02-trend.svg date label {index} differs from source")
    for key, stroke in (("downloadT3", "#2f67e8"), ("incomeUSPlusT1", "#f05a00"), ("coverage", "#0f766e")):
        lines = [node for group in children for node in group
                 if node.tag.rsplit("}", 1)[-1] == "path" and node.get("stroke") == stroke
                 and math.isclose(translate(group)[0], 117.8232, abs_tol=0.02)
                 and math.isclose(translate(group)[1], 308.7823, abs_tol=0.02)]
        if len(lines) != 1:
            errors.append(f"Chart 02-trend.svg must contain one curve for {key}")
            continue
        actual = [(float(x), float(y)) for x, y in re.findall(r"[ML]\s*([-+0-9.eE]+)\s+([-+0-9.eE]+)", lines[0].get("d", ""))]
        values = report_data["trend"][key]
        if len(actual) != len(values):
            errors.append(f"Chart 02-trend.svg {key} point count differs from source")
            continue
        for index, ((x, y), value) in enumerate(zip(actual, values)):
            expected_x = 1296 * index / (len(values) - 1)
            expected_y = 425.52 * (high - float(value)) / (high - low)
            if not (low <= float(value) <= high and math.isclose(x, expected_x, abs_tol=0.02) and math.isclose(y, expected_y, abs_tol=0.02)):
                errors.append(f"Chart 02-trend.svg {key} point {index} does not match source or axis")
    labels = [group for group in children if re.fullmatch(r"\d+(?:\.\d+)?", leaf_text(group)) and translate(group)[0] < 117.8232]
    labels.sort(key=lambda node: translate(node)[1], reverse=True)
    expected = [low + index * (high - low) / 7 for index in range(8)]
    if len(labels) != 8 or any(not math.isclose(float(leaf_text(node)), value, abs_tol=0.06) for node, value in zip(labels, expected)):
        errors.append("Chart 02-trend.svg tick labels disagree with its percentage axis")


def check_regions_chart_geometry(report_data, path, errors):
    root = ET.parse(path).getroot()
    axis = percent_axis(root, (0, 35), errors, "05-regions.svg")
    if axis is None:
        return
    low, high = axis
    if low != 0:
        errors.append("Chart 05-regions.svg bars must start at zero")
    children = direct_main_children(root)
    for key, fill in (("download", "#2f67e8"), ("income", "#f05a00")):
        bars = [(group, node) for group in children for node in group if node.tag.rsplit("}", 1)[-1] == "rect" and node.get("fill") == fill and node.get("height") == "48.4"]
        bars.sort(key=lambda pair: translate(pair[0])[1])
        rows = report_data["regions"]["rows"]
        if len(bars) != len(rows):
            errors.append(f"Chart 05-regions.svg {key} bar count differs from source")
            continue
        for (group, rect), row in zip(bars, rows):
            value = float(row[key])
            expected_width = 572.25 * value / high
            if not (0 <= value <= high and math.isclose(float(rect.get("width")), expected_width, abs_tol=0.02)):
                errors.append(f"Chart 05-regions.svg {row['name']} {key} width disagrees with source or axis")
        labels = [float(leaf_text(group)[:-1]) for group in children if re.fullmatch(r"\d+(?:\.\d+)?%", leaf_text(group)) and translate(group)[1] < 350 and (translate(group)[0] < 800) == (key == "download")]
        expected = [high * ratio / 35 for ratio in (0, 10, 20, 30, 35)]
        if len(labels) != 5 or any(not math.isclose(value, target, abs_tol=0.06) for value, target in zip(sorted(labels), expected)):
            errors.append(f"Chart 05-regions.svg {key} tick labels disagree with its percentage axis")


def check_analysis_to_report_data(analysis, report_data, errors):
    for side in ("download", "income"):
        for group in ("US", "T1", "T2", "T3"):
            close(f"report-data.global.{side}.{group}", report_data["global"][side][group], analysis["global"][side][group], errors)

    expected_trend = analysis["trend"]
    if "windowStart" in report_data["trend"]:
        try:
            if report_data["trend"]["windowStart"] != TREND_START.isoformat():
                raise ValueError("unexpected trend window start")
            trend_dates, expected_trend = select_trend_window(analysis["trend"])
            expected_dates = format_tick_dates(trend_dates)
            if report_data["trend"]["dates"] != expected_dates:
                errors.append("report-data.trend.dates differ from the approved date window")
            subtitle = f"{trend_dates[0].isoformat()}至{trend_dates[-1].isoformat()}·按周统计·单位：%"
            if report_data["trend"]["subtitle"] != subtitle:
                errors.append("report-data.trend.subtitle differs from the approved date window")
        except (KeyError, TypeError, ValueError) as exc:
            errors.append(f"Invalid trend date window: {exc}")
            expected_trend = {key: [] for key in ("downloadT3", "incomeUSPlusT1", "coverage")}

    for key in ("downloadT3", "incomeUSPlusT1", "coverage"):
        actual = report_data["trend"][key]
        expected = expected_trend[key]
        if len(actual) != len(expected):
            errors.append(f"report-data.trend.{key}: length={len(actual)}, expected={len(expected)}")
            continue
        for index, (a, e) in enumerate(zip(actual, expected)):
            close(f"report-data.trend.{key}[{index}]", a, e, errors)

    analysis_categories = {row["name"]: row for row in analysis["category"]["rows"]}
    for row in report_data["category"]["rows"]:
        expected = analysis_categories[row["name"]]
        for key in ("download", "income", "coverage"):
            close(f"report-data.category.{row['name']}.{key}", row[key], expected[key], errors)

    analysis_countries = {row["name"]: row for row in analysis["categoryCountries"]["rows"]}
    for row in report_data["categoryCountries"]["rows"]:
        expected = analysis_countries[row["name"]]["countries"]
        actual = row["countries"]
        if [item["country"] for item in actual] != [item["country"] for item in expected]:
            errors.append(f"report-data.categoryCountries.{row['name']}: country order/set differs")
        for item, source in zip(actual, expected):
            close(f"report-data.categoryCountries.{row['name']}.{item['country']}", item["share"], source["share"], errors)
        expected_other = max(0.0, 100.0 - sum(float(item["share"]) for item in expected))
        close(f"report-data.categoryCountries.{row['name']}.other", row.get("other", expected_other), expected_other, errors)

    for actual, expected in zip(report_data["regions"]["rows"], analysis["regions"]["rows"]):
        if actual["name"] != expected["name"]:
            errors.append(f"report-data.regions: row name {actual['name']} != {expected['name']}")
        for key in ("download", "income"):
            close(f"report-data.regions.{actual['name']}.{key}", actual[key], expected[key], errors)


def check_demo_tables(analysis, demo_content, errors):
    tables = parse_tables(demo_content)
    if len(tables) != 5:
        errors.append(f"Demo table count={len(tables)}, expected=5")
        return
    report = analysis["report"]

    expected_global = report["global_rows"]
    for actual, expected in zip(tables[0], expected_global):
        values = [value for cell in actual[1:5] for value in numbers(cell)]
        expected_values = [expected[key] for key in ("download_all", "download_recent", "income_all", "income_recent")]
        if len(values) != 4:
            errors.append(f"Demo global row {expected['group']} has {len(values)} numeric values")
        else:
            for index, (value, target) in enumerate(zip(values, expected_values)):
                close(f"Demo.global.{expected['group']}[{index}]", value, target, errors)

    expected_trend = report["trend_rows"]
    for actual, expected in zip(tables[1], expected_trend):
        values = [value for cell in actual[1:5] for value in numbers(cell)]
        expected_values = [expected[key] for key in ("all", "previous", "recent", "change")]
        if len(values) != 4:
            errors.append(f"Demo trend row {expected['label']} has {len(values)} numeric values")
        else:
            for index, (value, target) in enumerate(zip(values, expected_values)):
                close(f"Demo.trend.{expected['label']}[{index}]", value, target, errors)

    expected_category = report["category_rows"]
    for actual, expected in zip(tables[2], expected_category):
        values = numbers(actual[3]) + numbers(actual[4])
        expected_values = [expected["coverage"], expected["download_focus"], expected["iap_value"], expected["coverage"]]
        if len(values) != 4:
            errors.append(f"Demo category row {expected['category']} has {len(values)} numeric values")
        else:
            for index, (value, target) in enumerate(zip(values, expected_values)):
                close(f"Demo.category.{expected['category']}[{index}]", value, target, errors)

    expected_countries = report["category_country_rows"]
    for actual, expected in zip(tables[3], expected_countries):
        values = numbers(actual[3])
        expected_values = [value for item in expected["all_recent"] for value in (item["share"], item["recent"])]
        if len(values) != len(expected_values):
            errors.append(f"Demo categoryCountries row {expected['category']} has {len(values)} numeric values")
        else:
            for index, (value, target) in enumerate(zip(values, expected_values)):
                close(f"Demo.categoryCountries.{expected['category']}[{index}]", value, target, errors)

    expected_diag = report["diagnosis_rows"]
    for actual, expected in zip(tables[4], expected_diag):
        values = numbers(actual[2]) + numbers(actual[3]) + numbers(actual[4])
        expected_values = [expected[key] for key in ("download_all", "download_recent", "income_all", "income_recent")]
        if len(values) != 4:
            errors.append(f"Demo diagnosis row {expected['group']} has {len(values)} numeric values")
        else:
            for index, (value, target) in enumerate(zip(values, expected_values)):
                close(f"Demo.diagnosis.{expected['group']}[{index}]", value, target, errors)


def check_chart_values(analysis, report_data, charts_dir, errors):
    expected = {
        "01-global.svg": [
            report_data["global"][side][group]
            for side in ("download", "income")
            for group in ("US", "T1", "T2", "T3")
        ],
        "02-trend.svg": [report_data["trend"][key][-1] for key in ("downloadT3", "incomeUSPlusT1", "coverage")],
        "03-category.svg": [value for row in report_data["category"]["rows"] for value in (row["download"], row["income"], row["coverage"])],
        "04-countries.svg": [item["share"] for row in report_data["categoryCountries"]["rows"] for item in row["countries"]],
        "05-regions.svg": [value for row in report_data["regions"]["rows"] for value in (row["download"], row["income"])],
    }
    for name, values in expected.items():
        path = Path(charts_dir) / name
        if not path.is_file():
            errors.append(f"Missing chart {name}")
            continue
        if name == "04-countries.svg":
            check_country_chart_geometry(report_data, path, errors)
            continue
        if name == "02-trend.svg":
            check_trend_chart_geometry(report_data, path, errors)
        if name == "05-regions.svg":
            check_regions_chart_geometry(report_data, path, errors)
        text = chart_text(path)
        for value in values:
            tokens = chart_tokens(value)
            if not any(token in text for token in tokens):
                errors.append(f"Chart {name} is missing source value {pct(value)}")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--analysis", required=True)
    parser.add_argument("--report-data", required=True)
    parser.add_argument("--demo", required=True)
    parser.add_argument("--charts-dir", required=True)
    parser.add_argument("--require-trend-window", action="store_true")
    args = parser.parse_args()

    analysis = json.loads(Path(args.analysis).read_text(encoding="utf-8"))
    report_data = json.loads(Path(args.report_data).read_text(encoding="utf-8"))
    demo_content = read_document_content(args.demo)
    errors = []
    if args.require_trend_window and "windowStart" not in report_data.get("trend", {}):
        errors.append("report-data.trend.windowStart is required for newly generated reports")
    check_analysis_to_report_data(analysis, report_data, errors)
    check_demo_tables(analysis, demo_content, errors)
    check_chart_values(analysis, report_data, args.charts_dir, errors)
    if errors:
        print("REPORT_NUMERIC_PARITY: FAIL")
        for error in errors:
            print(f"- {error}")
        raise SystemExit(1)
    print("REPORT_NUMERIC_PARITY: PASS")


if __name__ == "__main__":
    main()
