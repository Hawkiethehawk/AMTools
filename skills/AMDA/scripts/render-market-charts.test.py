"""Check percentage scaling without changing the approved chart geometry."""
import copy
from datetime import date, timedelta
import importlib.util
import json
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import unittest
import xml.etree.ElementTree as ET


ROOT = Path(__file__).resolve().parents[3]
PROJECT = ROOT / "skills" / "AMDA"
CHARTS = PROJECT / "output" / "charts"
PWSH = r"C:\Users\cy\AppData\Local\Microsoft\WindowsApps\pwsh.exe"
SPEC = importlib.util.spec_from_file_location("numeric_parity", Path(__file__).with_name("verify-report-numeric-parity.py"))
PARITY = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(PARITY)
NS = {"s": "http://www.w3.org/2000/svg"}


def position(node):
    return tuple(float(value) for value in re.fullmatch(r"translate\(\s*([-+0-9.eE]+)[,\s]+([-+0-9.eE]+)\s*\)", node.get("transform")).groups())


def value_text(node):
    return node.find("s:text", NS)


class PercentageAxisTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        CHARTS.mkdir(parents=True, exist_ok=True)
        cls.work = Path(tempfile.mkdtemp(prefix="axis-regression-", dir=CHARTS)).resolve()
        assert cls.work.is_relative_to(CHARTS.resolve())
        cls.fixture = json.loads((PROJECT / "examples" / "current-report-data.json").read_text(encoding="utf-8-sig"))

    @classmethod
    def tearDownClass(cls):
        assert cls.work.is_relative_to(CHARTS.resolve()) and cls.work.name.startswith("axis-regression-")
        shutil.rmtree(cls.work)

    def render(self, data, name, success=True):
        target = self.work / name
        source = self.work / (name + ".json")
        source.write_text(json.dumps(data, ensure_ascii=False), encoding="utf-8")
        run = subprocess.run([PWSH, "-NoProfile", "-File", str(PROJECT / "scripts" / "render-market-charts.ps1"), "-DataPath", str(source), "-OutputDir", str(target)], capture_output=True, encoding="utf-8", errors="replace")
        if success:
            self.assertEqual(run.returncode, 0, run.stdout[-1000:] + run.stderr[-1000:])
            self.assertIn("CHART_LAYOUT_CHECK: PASS", run.stdout)
            errors = []
            PARITY.check_trend_chart_geometry(data, target / "02-trend.svg", errors)
            PARITY.check_regions_chart_geometry(data, target / "05-regions.svg", errors)
            self.assertEqual(errors, [])
        else:
            self.assertNotEqual(run.returncode, 0)
            self.assertIn("must be between 0 and 100", run.stderr)
        return target

    def test_approved_default_ranges_preserved(self):
        target = self.render(self.fixture, "default")
        self.assertEqual(ET.parse(target / "02-trend.svg").getroot().get("data-amda-axis-min"), "30")
        self.assertEqual(ET.parse(target / "02-trend.svg").getroot().get("data-amda-axis-max"), "65")
        self.assertEqual(ET.parse(target / "05-regions.svg").getroot().get("data-amda-axis-max"), "35")

    def test_high_percentages_scale_both_axes(self):
        data = copy.deepcopy(self.fixture)
        data["trend"]["coverage"][-1] = 95.2
        data["trend"]["downloadT3"][0] = 69.8
        data["regions"]["rows"][1]["download"] = 44.4
        # A long download bar must not be mistaken for the coverage column.
        data["category"]["rows"][2]["download"] = 96.3
        target = self.render(data, "high")
        self.assertEqual(ET.parse(target / "02-trend.svg").getroot().get("data-amda-axis-max"), "100")
        self.assertEqual(ET.parse(target / "05-regions.svg").getroot().get("data-amda-axis-max"), "70")
        # Correct text alone must not hide a distorted curve or bar width.
        for name, checker, shape in (("02-trend.svg", PARITY.check_trend_chart_geometry, "path"), ("05-regions.svg", PARITY.check_regions_chart_geometry, "rect")):
            tree = ET.parse(target / name)
            for node in tree.getroot().iter():
                if shape == "path" and node.tag.endswith("path") and node.get("stroke") == "#2f67e8" and len(node.get("d", "")) > 100:
                    node.set("d", node.get("d").replace("M 0 ", "M 2 ", 1)); break
                if shape == "rect" and node.tag.endswith("rect") and node.get("fill") == "#2f67e8" and node.get("height") == "48.4":
                    node.set("width", str(float(node.get("width")) + 5)); break
            tree.write(target / name, encoding="unicode")
            errors = []
            checker(data, target / name, errors)
            self.assertTrue(errors, name)

    def test_zero_and_full_percent_remain_visible(self):
        data = copy.deepcopy(self.fixture)
        data["trend"]["coverage"][0] = 0
        data["trend"]["coverage"][-1] = 100
        data["regions"]["rows"][0]["download"] = 100
        self.render(data, "extremes")

    def test_invalid_percentages_are_rejected(self):
        for index, value in enumerate((-0.1, 100.1, "NaN", "Infinity")):
            with self.subTest(value=value):
                data = copy.deepcopy(self.fixture)
                data["trend"]["coverage"][0] = value
                self.render(data, f"invalid-{index}", success=False)

    def assert_layout_rejected(self, target, filename, mutate, expected_error):
        path = target / filename
        original = path.read_text(encoding="utf-8")
        try:
            tree = ET.parse(path)
            mutate(tree.getroot())
            tree.write(path, encoding="unicode")
            run = subprocess.run([PWSH, "-NoProfile", "-File", str(PROJECT / "scripts" / "verify-chart-layout.ps1"), "-InputDir", str(target)], capture_output=True, encoding="utf-8", errors="replace")
            self.assertNotEqual(run.returncode, 0)
            self.assertIn(expected_error, run.stdout)
        finally:
            path.write_text(original, encoding="utf-8")

    def test_small_global_segment_and_short_region_bars_use_complete_external_labels(self):
        data = copy.deepcopy(self.fixture)
        data["global"]["download"] = {"US": 10.1, "T1": 1.9, "T2": 29.3, "T3": 58.1, "other": 0.6}
        for row, (download, income) in zip(data["regions"]["rows"], [(10.1, 35.2), (44.4, 3.0), (21.1, 5.9), (15.8, 14.9)]):
            row.update(download=download, income=income)
        target = self.render(data, "small-labels")
        global_root = ET.parse(target / "01-global.svg").getroot()
        t1 = global_root.find(".//s:g[@data-amda-global-value='download.T1']", NS)
        self.assertEqual("".join(value_text(t1).itertext()), "T1 1.9%")
        self.assertEqual(t1.get("data-amda-placement"), "outside")
        self.assertEqual(value_text(t1).get("fill"), "#182230")
        self.assertEqual(value_text(t1).get("text-anchor"), "start")
        self.assertIsNotNone(global_root.find(".//s:g[@data-amda-global-leader='download.T1']/s:path", NS))
        for code in ("US", "T2", "T3"):
            label = global_root.find(f".//s:g[@data-amda-global-value='download.{code}']", NS)
            self.assertEqual(label.get("data-amda-placement"), "inside")
            self.assertEqual(value_text(label).get("fill"), "#ffffff")

        region_main = list(ET.parse(target / "05-regions.svg").getroot())[1]
        for side, color in (("download", "#2f67e8"), ("income", "#f05a00")):
            bars = sorted([node for node in region_main if (rect := node.find("s:rect", NS)) is not None and rect.get("fill") == color and rect.get("height") == "48.4"], key=lambda node: position(node)[1])
            labels = sorted([node for node in region_main if node.get("data-amda-region-value") == side], key=lambda node: position(node)[1])
            for index, (bar, label) in enumerate(zip(bars, labels)):
                expected_outside = (side == "download" and index == 0) or (side == "income" and index in (1, 2))
                self.assertEqual(label.get("data-amda-placement"), "outside" if expected_outside else "inside")
                if expected_outside:
                    rect = bar.find("s:rect", NS)
                    edge = position(bar)[0] if side == "download" else position(bar)[0] + float(rect.get("width"))
                    self.assertAlmostEqual(position(label)[0], edge + (-12 if side == "download" else 12), places=3)
                    self.assertEqual(value_text(label).get("fill"), "#182230")
                    self.assertEqual(value_text(label).get("text-anchor"), "end" if side == "download" else "start")
                else:
                    self.assertEqual(value_text(label).get("fill"), "#ffffff")

        def remove_leader(root):
            main = list(root)[1]
            main.remove(main.find("s:g[@data-amda-global-leader='download.T1']", NS))
        self.assert_layout_rejected(target, "01-global.svg", remove_leader, "external label must have one leader")
        self.assert_layout_rejected(target, "01-global.svg", lambda root: value_text(root.find(".//s:g[@data-amda-global-value='download.T1']", NS)).set("fill", "#ffffff"), "short segment requires a dark external value label")
        self.assert_layout_rejected(target, "05-regions.svg", lambda root: root.find(".//s:g[@data-amda-region-value='download']", NS).set("transform", "translate(687, 391.9652)"), "value label far-end gap or original inset")

    def test_adjacent_tiny_global_segments_have_separated_external_labels(self):
        data = copy.deepcopy(self.fixture)
        data["global"]["download"] = {"US": 1, "T1": 1, "T2": 1, "T3": 96, "other": 1}
        target = self.render(data, "adjacent-small")
        root = ET.parse(target / "01-global.svg").getroot()
        labels = [root.find(f".//s:g[@data-amda-global-value='download.{code}']", NS) for code in ("US", "T1", "T2")]
        ys = sorted(position(node)[1] for node in labels)
        self.assertTrue(all(node.get("data-amda-placement") == "outside" for node in labels))
        self.assertTrue(all(after - before >= 35.9 for before, after in zip(ys, ys[1:])))
        def overlap(root):
            nodes = [root.find(f".//s:g[@data-amda-global-value='download.{code}']", NS) for code in ("US", "T1")]
            nodes[1].set("transform", nodes[0].get("transform"))
        self.assert_layout_rejected(target, "01-global.svg", overlap, "external value labels overlap")

    def test_short_trend_window_preserves_every_point(self):
        for count in (2, 3, 5, 11):
            with self.subTest(count=count):
                data = copy.deepcopy(self.fixture)
                weeks = [date(2026, 10, 26) + timedelta(weeks=index) for index in range(count)]
                pattern = "%Y/%m/%d" if weeks[-1].year != weeks[0].year else "%m/%d"
                data["trend"]["dates"] = [week.strftime(pattern) for week in weeks]
                data["trend"]["subtitle"] = f"{weeks[0].isoformat()}至{weeks[-1].isoformat()}·按周统计·单位：%"
                for key in ("downloadT3", "incomeUSPlusT1", "coverage"):
                    values = data["trend"][key]
                    data["trend"][key] = [values[index % len(values)] for index in range(count)]
                data["trend"]["windowStart"] = "2026-10-26"
                target = self.render(data, f"short-trend-{count}")
                svg = ET.parse(target / "02-trend.svg").getroot()
                self.assertIn("重点分组变化", "".join(svg.itertext()))
                self.assertNotIn("全部周期重点分组变化", "".join(svg.itertext()))
                data["trend"]["downloadT3"][0] += 1
                errors = []
                PARITY.check_trend_chart_geometry(data, target / "02-trend.svg", errors)
                self.assertTrue(errors)
                data["trend"]["downloadT3"][0] -= 1
                tree = ET.parse(target / "02-trend.svg")
                tree.find(".//s:g[@id='renderer-date-0']//s:tspan/s:tspan", NS).text = "01/01"
                tree.write(target / "02-trend.svg", encoding="unicode")
                errors = []
                PARITY.check_trend_chart_geometry(data, target / "02-trend.svg", errors)
                self.assertTrue(any("date label" in error for error in errors))

    def test_country_legend_spacing_and_overflow(self):
        data = copy.deepcopy(self.fixture)
        codes = ["IN", "BR", "ID", "MX", "PK", "RU", "EG", "IT", "MA"]
        for index, country in enumerate(c for row in data["categoryCountries"]["rows"] for c in row["countries"]):
            country["country"] = codes[index % len(codes)]
        target = self.render(data, "country-legend")
        root = ET.parse(target / "04-countries.svg").getroot()
        items = [group for group in root.findall(".//s:g", NS)
                 if (rect := group.find("s:rect", NS)) is not None
                 and rect.get("width") == "17.6" and group.find("s:text/s:tspan", NS) is not None]
        self.assertEqual(len(items), 9)
        bounds = []
        for item in items:
            rect = item.find("s:rect", NS)
            label = item.find("s:text", NS)
            span = label.find("s:tspan", NS)
            bounds.append((float(rect.get("x")), float(span.get("x")) + float(label.get("font-size")) * len(span.text)))
        bounds.sort()
        self.assertTrue(all(nxt[0] - prev[1] >= 72 for prev, nxt in zip(bounds, bounds[1:])))
        self.assertAlmostEqual((bounds[0][0] + bounds[-1][1]) / 2, 745, places=3)

        def overlap(root):
            groups = [group for group in root.findall(".//s:g", NS)
                      if (rect := group.find("s:rect", NS)) is not None
                      and rect.get("width") == "17.6" and group.find("s:text/s:tspan", NS) is not None]
            groups[1].find("s:rect", NS).set("x", "200")
            groups[1].find("s:text/s:tspan", NS).set("x", "228")
        self.assert_layout_rejected(target, "04-countries.svg", overlap, "legend items are too close")

        overflow = copy.deepcopy(data)
        overflow_codes = codes + ["CA", "AU"]
        for index, country in enumerate(c for row in overflow["categoryCountries"]["rows"] for c in row["countries"]):
            country["country"] = overflow_codes[index % len(overflow_codes)]
        source = self.work / "country-overflow.json"
        source.write_text(json.dumps(overflow, ensure_ascii=False), encoding="utf-8")
        run = subprocess.run([PWSH, "-NoProfile", "-File", str(PROJECT / "scripts" / "render-category-countries-chart.ps1"),
                              "-DataPath", str(source), "-OutputPath", str(self.work / "overflow.svg")],
                             capture_output=True, encoding="utf-8", errors="replace")
        self.assertNotEqual(run.returncode, 0)
        self.assertIn("Country legend does not fit", run.stderr)

    def test_global_label_fit_boundary_and_zero_segments(self):
        for name, height, expected in (("below", 35.9, "outside"), ("at", 36.0, "inside"), ("above", 36.1, "inside"), ("zero", 0, "outside")):
            with self.subTest(boundary=name):
                data = copy.deepcopy(self.fixture)
                t1 = 100 * height / 462
                data["global"]["download"] = {"US": 10, "T1": t1, "T2": 25, "T3": 64 - t1, "other": 1}
                target = self.render(data, "boundary-" + name)
                root = ET.parse(target / "01-global.svg").getroot()
                label = root.find(".//s:g[@data-amda-global-value='download.T1']", NS)
                self.assertEqual(label.get("data-amda-placement"), expected)


if __name__ == "__main__":
    unittest.main()
