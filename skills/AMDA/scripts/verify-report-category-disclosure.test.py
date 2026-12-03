"""Isolated regression tests for report category absence disclosure."""

import importlib.util
import json
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import unittest
import xml.etree.ElementTree as ET


SCRIPT = Path(__file__).with_name("verify-report-category-disclosure.py")
SPEC = importlib.util.spec_from_file_location("category_disclosure", SCRIPT)
VERIFIER = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(VERIFIER)
CHARTS = SCRIPT.parent.parent / "output" / "charts"
MISSING = ("Customization & Ringtones", "Browsers & Search Engines")
INCOME_MISSING = "PDF Editors & Docusign"


def analysis():
    latest = {"date": "2026-10-12", "missing_categories": list(MISSING)}
    return {"metadata": {"category_completeness": {
        "weekly": [{"date": "2026-10-05", "missing_categories": []}, latest],
        "latest_week": latest,
        "weekly_category_composition_stable": False,
        "recent_four_weeks": {"week_count": 4, "categories": {
            MISSING[0]: {"record_week_count": 3}, MISSING[1]: {"record_week_count": 3},
            INCOME_MISSING: {"record_week_count": 4},
        }},
    }}}


SCOPE = "2026-10-12未取得Customization & Ringtones、Browsers & Search Engines记录，历史记录保留，缺失不补零。收入数据覆盖率仅以已有应用×周记录为分母。"
TREND = "本周样本品类构成由7类变为5类，不宜与完整周直接比较，不能单独归因于市场变化。"
CATEGORY = "Customization & Ringtones、Browsers & Search Engines最近4周窗口中仅3个周表有记录，近期判断基于现有样本。"


def red_bold(value):
    return f'<b><span text-color="red">{value}</span></b>'


def xml_escape_fragment(value):
    return re.sub(r'&(?!amp;|lt;|gt;|quot;|apos;)', '&amp;', value)


def document(scope=SCOPE, trend=TREND, category=CATEGORY, style_scope=True):
    if style_scope:
        scope = red_bold(scope)
    return (f"<h1>数据范围与口径</h1><ol><li><p>{xml_escape_fragment(scope)}</p></li></ol>"
            f"<h1>二、近期趋势与数据可信度</h1><p>{xml_escape_fragment(trend)}</p>"
            f"<h1>三、品类×分组结构：规模层与收入层分开看</h1><p>{xml_escape_fragment(category)}</p>")


def check(content, source=None):
    return VERIFIER.validate_disclosure(source or analysis(), ET.fromstring("<root>" + content + "</root>"))


class DisclosureTests(unittest.TestCase):
    def test_valid_candidate_and_alternative_wording(self):
        self.assertEqual(check(document()), [])
        alternate_scope = "2026年10月12日Customization & Ringtones与Browsers & Search Engines暂无新记录，缺失不能视为零值；收入覆盖率基于实际纳入的应用×周记录，分母不含缺失品类。"
        alternate_trend = "各周纳入品类范围不同，不能直接对比市场增长。"
        alternate_category = "Customization & Ringtones与Browsers & Search Engines近四周仅三周有数据，使用实际取得的样本。"
        self.assertEqual(check(document(alternate_scope, alternate_trend, alternate_category)), [])

    def test_missing_disclosure_requires_red_text_and_bold_together(self):
        for styled in (SCOPE, f'<span text-color="red">{SCOPE}</span>', f'<b>{SCOPE}</b>',
                       f'<span text-color="rgb(216,57,49)">{SCOPE}</span>',
                       f'<b><span background-color="red">{SCOPE}</span></b>',
                       f'<b><span background-color="rgb(216,57,49)">{SCOPE}</span></b>',
                       f'<b><span text-color="blue">{SCOPE}</span></b>',
                       f'<b><span text-color="rgb(216,57,50)">{SCOPE}</span></b>',
                       f'<b><span style="color:red">{SCOPE}</span></b>'):
            with self.subTest(styled=styled):
                errors = check(document(scope=styled, style_scope=False))
                self.assertTrue(any("red text and bold in the same fragment" in error for error in errors))

    def test_unrelated_emphasis_or_other_section_does_not_prove_scope_style(self):
        content = document(scope=red_bold("注意样本变化。") + SCOPE, style_scope=False)
        self.assertTrue(check(content))
        content = document(scope=SCOPE, trend=red_bold(SCOPE + TREND), style_scope=False)
        self.assertTrue(check(content))

    def test_date_category_and_absence_must_share_one_styled_fragment(self):
        candidates = [
            red_bold("2026-10-12") + "未取得Customization & Ringtones、Browsers & Search Engines记录，" + red_bold("缺失不补零。") + SCOPE.split("。", 1)[1],
            "2026-10-12" + red_bold("未取得Customization & Ringtones、Browsers & Search Engines记录，历史记录保留，缺失不补零。") + SCOPE.split("。", 1)[1],
            red_bold("2026-10-12未取得Customization & Ringtones记录") + "；" + red_bold("Browsers & Search Engines记录缺失") + "，历史记录保留，缺失不补零。" + SCOPE.split("。", 1)[1],
            '<b><span text-color="red">2026-10-12未取得<span text-color="black">Customization &amp; Ringtones、Browsers &amp; Search Engines</span>记录，历史记录保留，缺失不补零。</span></b>' + SCOPE.split("。", 1)[1],
        ]
        for scope in candidates:
            with self.subTest(scope=scope):
                self.assertTrue(check(document(scope=scope, style_scope=False)))

    def test_semantic_red_aliases_reverse_nesting_and_adjacent_runs_are_valid(self):
        for color in ("red", "RED", "#f54a45", "rgb(245, 74, 69)", "rgb(247, 105, 100)", "rgb(216,57,49)", "rgb(216, 57, 49)"):
            with self.subTest(color=color):
                scope = f'<span text-color="{color}"><b>{SCOPE}</b></span>'
                self.assertEqual(check(document(scope=scope, style_scope=False)), [])
        scope = red_bold("2026-10-12") + red_bold(SCOPE.removeprefix("2026-10-12"))
        self.assertEqual(check(document(scope=scope, style_scope=False)), [])

    def test_each_actual_missing_week_requires_its_own_styled_disclosure(self):
        source = analysis()
        source["metadata"]["category_completeness"]["weekly"][0]["missing_categories"] = [MISSING[0]]
        previous = f"2026-10-05未取得{MISSING[0]}记录；"
        self.assertTrue(check(document(scope=previous + red_bold(SCOPE), style_scope=False), source))
        self.assertEqual(check(document(scope=red_bold(previous) + red_bold(SCOPE), style_scope=False), source), [])

    def test_table_or_code_emphasis_cannot_replace_scope_emphasis(self):
        for tag in ("table", "code", "pre", "whiteboard"):
            with self.subTest(tag=tag):
                hidden = f'<{tag}><p>{xml_escape_fragment(red_bold(SCOPE))}</p></{tag}>'
                self.assertTrue(check(document(scope=hidden + SCOPE, style_scope=False)))

    def test_missing_date_category_or_absence_evidence_is_rejected(self):
        for scope in [SCOPE.replace("2026-10-12", "2026-10-05"), SCOPE.replace(MISSING[1], "其他品类"),
                      SCOPE.replace("未取得", "已取得"),
                      "2026-10-12Customization & Ringtones有记录，Browsers & Search Engines缺失，收入字段缺失不补零。收入数据覆盖率仅以已有记录为分母。"]:
            self.assertTrue(check(document(scope=scope)))

    def test_zero_and_denominator_disclosures_are_required(self):
        self.assertTrue(check(document(scope=SCOPE.replace("缺失不补零", "缺失待补"))))
        self.assertTrue(check(document(scope=SCOPE.replace("已有应用×周记录", "有收入Top5的记录"))))

    def test_trend_qualification_must_be_in_trend_prose(self):
        self.assertTrue(check(document(scope=SCOPE + TREND, trend="本周下载侧结构改善。")))

    def test_actual_record_week_count_must_be_in_category_prose(self):
        for category in [CATEGORY.replace("3个", "4个"), CATEGORY.replace("3个", "2个"),
            CATEGORY.replace("3个", "十三个"), "Customization & Ringtones与Browsers & Search Engines历史方向稳定。",
                         "Customization & Ringtones最近4周有2个周表记录，Browsers & Search Engines最近4周有3个周表记录。"]:
            self.assertTrue(check(document(category=category)))
        self.assertTrue(check(document(scope=SCOPE + CATEGORY, category="Customization & Ringtones与Browsers & Search Engines历史方向稳定。")))

    def test_table_only_disclosure_cannot_satisfy_narrative_gate(self):
        hidden = xml_escape_fragment(CATEGORY)
        content = document(category="历史方向保留。") + f"<table><tbody><tr><td><p>{hidden}</p></td></tr></tbody></table>"
        self.assertTrue(check(content))

    def test_complete_source_does_not_require_absence_disclosure(self):
        source = analysis()
        completeness = source["metadata"]["category_completeness"]
        for week in completeness["weekly"]:
            week["missing_categories"] = []
        completeness["weekly_category_composition_stable"] = True
        self.assertEqual(check("<h1>数据范围与口径</h1><p>本期采集完整。</p>", source), [])

    def test_missing_metadata_fails_closed(self):
        self.assertTrue(check(document(), {"metadata": {}}))
        source = analysis()
        source["metadata"]["category_completeness"]["recent_four_weeks"]["categories"] = {}
        self.assertTrue(check(document(), source))

    def test_readback_json_and_cli_markers(self):
        CHARTS.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(prefix="disclosure-test-", dir=CHARTS) as task_dir:
            source = Path(task_dir) / "analysis.json"
            readback = Path(task_dir) / "readback.json"
            source.write_text(json.dumps(analysis(), ensure_ascii=False), encoding="utf-8")
            readback.write_text(json.dumps({"ok": True, "data": {"document": {"content": document()}}}, ensure_ascii=False), encoding="utf-8")
            result = subprocess.run([sys.executable, str(SCRIPT), "--analysis", str(source), "--document", str(readback)],
                                    capture_output=True, text=True, encoding="utf-8", check=False)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn("REPORT_CATEGORY_DISCLOSURE: PASS", result.stdout)
            readback.write_text("<p>incomplete</p>", encoding="utf-8")
            result = subprocess.run([sys.executable, str(SCRIPT), "--analysis", str(source), "--demo", str(readback)],
                                    capture_output=True, text=True, encoding="utf-8", check=False)
            self.assertEqual(result.returncode, 1)
            self.assertIn("REPORT_CATEGORY_DISCLOSURE: FAIL", result.stdout)


if __name__ == "__main__":
    unittest.main()
