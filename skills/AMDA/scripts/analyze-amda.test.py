"""Regression checks for category sample completeness in canonical AMDA data."""

import copy
import csv
import datetime as dt
import importlib.util
import io
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


SCRIPT = Path(__file__).with_name("analyze-amda.py")
SPEC = importlib.util.spec_from_file_location("analyze_amda", SCRIPT)
ANALYZER = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(ANALYZER)
DATES = [(dt.date(2026, 8, 24) + dt.timedelta(weeks=index)).isoformat() for index in range(8)]
MISSING = {"Customization & Ringtones", "Browsers & Search Engines"}
INCOME_MISSING = "PDF Editors & Docusign"


def scope_fixture():
    return {
        "scopeId": ANALYZER.CATEGORY_SCOPE_ID,
        "categories": ANALYZER.CATEGORY_DEFINITIONS,
        "approvedNewLabelWeeks": {label: DATES for label in ANALYZER.NEW_LABELS},
    }


def make_records(missing_latest=False, missing_income=False):
    records = []
    for date in DATES:
        for category in ANALYZER.CATEGORIES:
            if missing_latest and date == DATES[-1] and category in MISSING:
                continue
            income = {} if missing_income and date == DATES[-1] and category == INCOME_MISSING else {"US": 100.0}
            records.append({
                "_date": date,
                "品类": category,
                "_download_top5": {"IN": 10.0, "BR": 20.0, "MX": 30.0, "ID": 15.0, "VN": 25.0},
                "_income_top5": income,
            })
    return records


class CategoryCompletenessTests(unittest.TestCase):
    def test_complete_windows_have_no_missing_category_warning(self):
        result = ANALYZER.build_category_completeness(make_records(), DATES)
        self.assertTrue(result["all_weeks_complete"])
        self.assertTrue(result["weekly_category_composition_stable"])
        self.assertEqual(result["comparison_warnings"], [])
        for window in ("previous_four_weeks", "recent_four_weeks"):
            self.assertEqual(result[window]["week_count"], 4)
            for category in ANALYZER.CATEGORIES:
                coverage = result[window]["categories"][category]
                self.assertEqual(coverage["record_week_count"], 4)
                self.assertEqual(coverage["download_valid_week_count"], 4)
                self.assertEqual(coverage["income_valid_week_count"], 4)
                self.assertEqual(coverage["missing_dates"], [])

    def test_missing_category_is_distinct_from_income_field_missing(self):
        records = make_records(missing_latest=True, missing_income=True)
        original = copy.deepcopy(records)
        result = ANALYZER.build_category_completeness(records, DATES)
        self.assertEqual(records, original)
        latest = result["latest_week"]
        self.assertEqual(set(latest["missing_categories"]), MISSING)
        self.assertEqual(latest["record_count"], 5)
        self.assertEqual(len(latest["category_counts"]), 7)
        self.assertFalse(result["all_weeks_complete"])
        self.assertFalse(result["weekly_category_composition_stable"])
        recent = result["recent_four_weeks"]["categories"]
        for category in MISSING:
            self.assertEqual(latest["category_counts"][category], 0)
            self.assertEqual(recent[category]["record_week_count"], 3)
            self.assertEqual(recent[category]["missing_dates"], [DATES[-1]])
            self.assertEqual(result["previous_four_weeks"]["categories"][category]["record_week_count"], 4)
        self.assertEqual(recent[INCOME_MISSING]["record_week_count"], 4)
        self.assertEqual(recent[INCOME_MISSING]["income_valid_week_count"], 3)
        self.assertEqual(recent[INCOME_MISSING]["missing_dates"], [])
        codes = [warning["code"] for warning in result["comparison_warnings"]]
        self.assertEqual(codes.count("MISSING_WEEK_CATEGORIES"), 1)
        self.assertEqual(codes.count("WEEKLY_CATEGORY_COMPOSITION_CHANGED"), 1)
        self.assertEqual(codes.count("RECENT_CATEGORY_WEEKS_INCOMPLETE"), 2)

    def test_previous_window_has_its_own_record_and_metric_week_counts(self):
        records = [record for record in make_records() if not (record["_date"] == DATES[0] and record["品类"] == "Customization & Ringtones")]
        for record in records:
            if record["_date"] == DATES[1] and record["品类"] == "Browsers & Search Engines":
                record["_download_top5"] = {}
        result = ANALYZER.build_category_completeness(records, DATES)
        previous = result["previous_four_weeks"]["categories"]
        self.assertEqual(previous["Customization & Ringtones"]["record_week_count"], 3)
        self.assertEqual(previous["Customization & Ringtones"]["missing_dates"], [DATES[0]])
        self.assertEqual(previous["Browsers & Search Engines"]["record_week_count"], 4)
        self.assertEqual(previous["Browsers & Search Engines"]["download_valid_week_count"], 3)
        self.assertEqual(result["recent_four_weeks"]["categories"]["Customization & Ringtones"]["record_week_count"], 4)

    def test_cli_retains_historical_seven_categories_without_zero_imputation(self):
        records = make_records(missing_latest=True, missing_income=True)
        headers = ["序号", "应用标题", "品类", "发行商", "Tag路径", "近30天下载国Top5", "近30天收入国Top5"]
        sheets = []
        for date in DATES:
            stream = io.StringIO(newline="")
            writer = csv.writer(stream)
            writer.writerow(headers)
            for sequence, record in enumerate((row for row in records if row["_date"] == date), 1):
                writer.writerow([
                    sequence, record["品类"] + "测试应用", record["品类"], "测试发行商", "测试标签",
                    "IN 10% BR 20% MX 30% ID 15% VN 25%",
                    "US 100%" if record["_income_top5"] else "",
                ])
            sheets.append({"name": date.replace("-", ""), "data": {"annotated_csv": stream.getvalue()}})

        # AMDA runtime artifacts, including isolated test fixtures, stay under output/charts.
        with tempfile.TemporaryDirectory(prefix="analysis-completeness-test-", dir=ANALYZER.ROOT) as task_dir:
            raw = Path(task_dir) / "raw.json"
            output = Path(task_dir) / "analysis.json"
            scope = Path(task_dir) / "scope.json"
            raw.write_text(json.dumps({"sheets": sheets}, ensure_ascii=False), encoding="utf-8")
            scope.write_text(json.dumps(scope_fixture(), ensure_ascii=False), encoding="utf-8")
            completed = subprocess.run(
                [sys.executable, str(SCRIPT), "--raw", str(raw), "--scope", str(scope), "--output", str(output)],
                capture_output=True, text=True, encoding="utf-8", check=False,
            )
            self.assertEqual(completed.returncode, 0, completed.stdout + completed.stderr)
            result = json.loads(output.read_text(encoding="utf-8"))

        self.assertEqual(result["metadata"]["records"], 54)
        self.assertEqual(result["metadata"]["latest_week_record_count"], 5)
        self.assertEqual(len(result["category"]["rows"]), 7)
        self.assertEqual(len(result["categoryCountries"]["rows"]), 7)
        for category in MISSING:
            self.assertEqual(result["metadata"]["category_record_counts"][category], 7)
            row = next(row for row in result["category"]["rows"] if row["name"] == category)
            self.assertEqual(row["download"], 100.0)
            self.assertEqual(row["income"], 100.0)
        # Missing categories do not create two artificial zero-valued records.
        # The observed five rows retain their T3=50% distribution and 4/5 income coverage.
        self.assertEqual(result["trend"]["downloadT3"][-1], 50.0)
        self.assertEqual(result["trend"]["incomeUSPlusT1"][-1], 100.0)
        self.assertEqual(result["trend"]["coverage"][-1], 80.0)
        self.assertEqual(result["trend"]["coverage"][:-1], [100.0] * 7)
        self.assertEqual([len(result["report"][name]) for name in (
            "global_rows", "trend_rows", "category_rows", "category_country_rows", "diagnosis_rows"
        )], [4, 3, 7, 7, 7])
        completeness = result["metadata"]["category_completeness"]
        self.assertEqual(set(completeness["latest_week"]["missing_categories"]), MISSING)
        self.assertEqual(completeness["recent_four_weeks"]["categories"]["Customization & Ringtones"]["record_week_count"], 3)


if __name__ == "__main__":
    unittest.main()
