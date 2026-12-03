"""Regression coverage for the next-run trend chart date boundary."""
import copy
from datetime import date, timedelta
import importlib.util
from pathlib import Path
import unittest

from trend_window import TREND_START, format_tick_dates, select_trend_window

spec = importlib.util.spec_from_file_location("numeric_parity", Path(__file__).with_name("verify-report-numeric-parity.py"))
parity = importlib.util.module_from_spec(spec)
spec.loader.exec_module(parity)


def series(dates):
    return {"dates": dates, "downloadT3": list(range(len(dates))),
            "incomeUSPlusT1": [v + 10 for v in range(len(dates))],
            "coverage": [v + 20 for v in range(len(dates))]}


class TrendWindowTests(unittest.TestCase):
    def test_includes_start_and_crosses_year_without_changing_source(self):
        weeks = [date(2026, 10, 19) + timedelta(weeks=index) for index in range(12)]
        source = series([week.strftime("%Y/%m/%d") for week in weeks])
        original = copy.deepcopy(source)
        dates, values = select_trend_window(source)
        self.assertEqual(dates[0].isoformat(), "2026-10-26")
        self.assertEqual(dates[-1].isoformat(), "2027-01-04")
        self.assertEqual(format_tick_dates([dates[0], dates[-1]]), ["2026/10/26", "2027/01/04"])
        self.assertEqual(values["downloadT3"], list(range(1, 12)))
        self.assertEqual(values["incomeUSPlusT1"], list(range(11, 22)))
        self.assertEqual(values["coverage"], list(range(21, 32)))
        self.assertEqual(source, original)

    def test_missing_start_short_unordered_and_misaligned_fail(self):
        cases = [series(["2026/11/02", "2026/11/09"]),
                 series(["2026/10/19", "2026/10/26"]),
                 series(["2026/11/02", "2026/10/26"]),
                 series(["2026/10/26", "2026/10/26", "2026/11/02"]),
                 series(["2026/10/26", "2026/11/09"])]
        mismatch = series(["2026/10/26", "2026/11/02"])
        mismatch["coverage"].pop()
        cases.append(mismatch)
        for case in cases:
            with self.subTest(dates=case["dates"]), self.assertRaises(ValueError):
                select_trend_window(case)

    def test_numeric_parity_checks_dates_and_every_sliced_value(self):
        trend = series(["2026/10/19", "2026/10/26", "2026/11/02"])
        groups = {key: 25 for key in ("US", "T1", "T2", "T3")}
        analysis = {"trend": trend, "global": {"download": groups, "income": groups},
                    "category": {"rows": []}, "categoryCountries": {"rows": []}, "regions": {"rows": []}}
        report = {"global": analysis["global"], "category": {"rows": []},
                  "categoryCountries": {"rows": []}, "regions": {"rows": []},
                  "trend": {"windowStart": TREND_START.isoformat(), "dates": ["10/26", "11/02"],
                            "subtitle": "2026-10-26至2026-11-02·按周统计·单位：%",
                            "downloadT3": [1, 2], "incomeUSPlusT1": [11, 12], "coverage": [21, 22]}}
        errors = []
        parity.check_analysis_to_report_data(analysis, report, errors)
        self.assertEqual(errors, [])
        for mutate in (lambda x: x["trend"]["dates"].__setitem__(0, "10/19"),
                       lambda x: x["trend"]["downloadT3"].__setitem__(0, 0),
                       lambda x: x["trend"].__setitem__("subtitle", "wrong"),
                       lambda x: x["trend"].__setitem__("windowStart", "2026-11-02")):
            bad = copy.deepcopy(report)
            mutate(bad)
            errors = []
            parity.check_analysis_to_report_data(analysis, bad, errors)
            self.assertTrue(errors)
        legacy = copy.deepcopy(report)
        legacy["trend"] = copy.deepcopy(trend)
        errors = []
        parity.check_analysis_to_report_data(analysis, legacy, errors)
        self.assertEqual(errors, [])


if __name__ == "__main__":
    unittest.main()
