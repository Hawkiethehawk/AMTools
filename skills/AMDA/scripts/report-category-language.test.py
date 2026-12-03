"""Regressions for report-only Chinese names and canonical-data boundaries."""

import copy
import html
import importlib.util
import json
from pathlib import Path
import subprocess
import tempfile
import unittest
import xml.etree.ElementTree as ET

from report_categories import display_category, translate_category_text


SCRIPT_DIR = Path(__file__).parent
NAMES = {
    "休闲": "休闲",
    "超休闲": "超休闲",
    "Customization & Ringtones": "个性化与铃声",
    "Antivirus & Security": "杀毒与安全",
    "File Management": "文件管理",
    "PDF Editors & Docusign": "PDF编辑与电子签名",
    "Browsers & Search Engines": "浏览器与搜索引擎",
}


def load_script(name, filename):
    spec = importlib.util.spec_from_file_location(name, SCRIPT_DIR / filename)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


LANGUAGE = load_script("report_category_language", "verify-report-category-language.py")
DISCLOSURE = load_script("report_category_observations", "verify-report-category-disclosure.py")


def chinese_report():
    return "<h1>数据范围与口径</h1><p>品类为" + "、".join(NAMES.values()) + "</p>"


class ReportCategoryLanguageTests(unittest.TestCase):
    def test_seven_approved_names_have_exact_chinese_translations(self):
        for canonical, expected in NAMES.items():
            with self.subTest(category=canonical):
                self.assertEqual(display_category(canonical), expected)
        self.assertEqual(display_category("未映射的新标签"), "未映射的新标签")

    def test_prose_translation_does_not_rewrite_statistics_keys_or_values(self):
        source = {
            "categories": {
                "Customization & Ringtones": {"record_count": 17, "downloads": 2468},
                "File Management": {"record_count": 9, "downloads": 1357},
            },
            "first_observed_week": {"Customization & Ringtones": "2030-01-07"},
        }
        before = copy.deepcopy(source)
        rendered = [
            (display_category(key), dict(values))
            for key, values in source["categories"].items()
        ]
        narrative = translate_category_text(
            "Customization & Ringtones有17条记录；File Management有9条记录"
        )
        self.assertEqual(narrative, "个性化与铃声有17条记录；文件管理有9条记录")
        self.assertEqual(rendered[0], ("个性化与铃声", {"record_count": 17, "downloads": 2468}))
        self.assertEqual(source, before)
        self.assertNotIn("个性化与铃声", source["categories"])

    def test_chinese_report_and_chart_are_accepted(self):
        chart = '<svg xmlns="http://www.w3.org/2000/svg"><text>文件管理</text></svg>'
        self.assertEqual(LANGUAGE.validate_language(chinese_report(), [chart]), [])

    def test_english_residue_is_rejected_even_when_chinese_names_exist(self):
        for canonical, chinese in NAMES.items():
            if canonical == chinese:
                continue
            with self.subTest(category=canonical):
                report = chinese_report() + "<p>" + html.escape(canonical) + "</p>"
                self.assertIn(
                    "Report still uses an English category label",
                    LANGUAGE.validate_language(report),
                )

    def test_missing_chinese_category_is_rejected(self):
        report = chinese_report().replace("、浏览器与搜索引擎", "")
        self.assertIn(
            "Report is missing a Chinese category label",
            LANGUAGE.validate_language(report),
        )

    def test_english_chart_residue_is_rejected_independently_of_report(self):
        chart = '<svg xmlns="http://www.w3.org/2000/svg"><text>Antivirus &amp; Security</text></svg>'
        self.assertEqual(
            LANGUAGE.validate_language(chinese_report(), [chart]),
            ["Chart still uses an English category label"],
        )

    def test_canonical_names_match_chinese_observed_week_statements(self):
        for canonical, chinese in NAMES.items():
            if canonical == chinese:
                continue
            with self.subTest(category=canonical):
                prose = f"{chinese}最近4周窗口中仅1个周表有记录，近期判断基于现有样本。"
                # The disclosure parser supplies normalized paragraph text to this helper.
                parsed_prose = DISCLOSURE.text(ET.fromstring("<p>" + prose + "</p>"))
                self.assertTrue(DISCLOSURE.has_observed_weeks(parsed_prose, canonical, 1, 4))

    def test_observed_week_counts_stay_bound_to_the_named_category(self):
        prose = "个性化与铃声最近4周窗口中仅1个周表有记录；文件管理最近4周窗口中仅3个周表有记录。"
        self.assertFalse(DISCLOSURE.has_observed_weeks(prose, "File Management", 1, 4))
        self.assertFalse(DISCLOSURE.has_observed_weeks(prose, "Customization & Ringtones", 1, 3))
        self.assertTrue(DISCLOSURE.has_observed_weeks(prose, "File Management", 3, 4))

    def test_long_chinese_chart_labels_wrap_without_changing_name_or_center(self):
        powershell = r"C:\Users\cy\AppData\Local\Microsoft\WindowsApps\pwsh.exe"
        script = r'''param([string]$HelperPath)
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)
. $HelperPath
[xml]$svg = '<svg xmlns="http://www.w3.org/2000/svg"><text id="pdf" font-size="36" data-amda-category-label="PDF编辑与电子签名" data-amda-label-center-y="140"><tspan x="200" y="140">PDF编辑与电子签名</tspan></text><text id="browser" font-size="36" data-amda-category-label="浏览器与搜索引擎" data-amda-label-center-y="240"><tspan x="200" y="240">浏览器与搜索引擎</tspan></text></svg>'
$labels = @('PDF编辑与电子签名', '浏览器与搜索引擎')
$results = @()
foreach ($pass in 1..2) {
    Set-FittedCategoryLabels -Svg $svg -Labels $labels
    foreach ($text in @($svg.SelectNodes(".//*[local-name()='text']"))) {
        $spans = @($text.SelectNodes("./*[local-name()='tspan']"))
        $results += [ordered]@{
            pass = $pass
            id = $text.GetAttribute('id')
            parts = @($spans | ForEach-Object { $_.InnerText })
            joined = $text.InnerText
            label = $text.GetAttribute('data-amda-category-label')
            center = [double]$text.GetAttribute('data-amda-label-center-y')
            positions = @($spans | ForEach-Object { [double]$_.GetAttribute('y') })
        }
    }
}
$results | ConvertTo-Json -Depth 5 -Compress
'''
        with tempfile.TemporaryDirectory() as temporary_dir:
            path = Path(temporary_dir) / "fit-label-fixture.ps1"
            path.write_text(script, encoding="utf-8")
            result = subprocess.run(
                [powershell, "-NoProfile", "-File", str(path),
                 "-HelperPath", str(SCRIPT_DIR / "fit-chart-labels.ps1")],
                capture_output=True, encoding="utf-8", check=False,
            )
        self.assertEqual(result.returncode, 0, result.stderr)
        rows = json.loads(result.stdout)
        self.assertEqual(len(rows), 4)
        expected = {
            "pdf": ("PDF编辑与电子签名", ["PDF编辑与", "电子签名"], 140),
            "browser": ("浏览器与搜索引擎", ["浏览器与", "搜索引擎"], 240),
        }
        for row in rows:
            with self.subTest(pass_number=row["pass"], category=row["id"]):
                label, parts, center = expected[row["id"]]
                self.assertEqual(row["parts"], parts)
                self.assertEqual(row["joined"], label)
                self.assertEqual(row["label"], label)
                self.assertEqual(row["center"], center)
                self.assertEqual(sum(row["positions"]) / 2, center)


if __name__ == "__main__":
    unittest.main()
