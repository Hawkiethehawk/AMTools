"""Focused checks for category-limit prose in the fixed AMDA report builder."""

import copy
import importlib.util
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch
import xml.etree.ElementTree as ET


SCRIPT = Path(__file__).with_name("build-amda-demo.py")
SPEC = importlib.util.spec_from_file_location("build_amda_demo", SCRIPT)
BUILDER = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(BUILDER)

MISSING = ("Customization & Ringtones", "Browsers & Search Engines")
INCOME_MISSING = "PDF Editors & Docusign"


def source_metadata():
    return {"category_completeness": {
        "weekly": [
            {"date": "2026-10-05", "missing_categories": []},
            {"date": "2026-10-12", "missing_categories": list(MISSING)},
        ],
        "recent_four_weeks": {"week_count": 4, "categories": {
            MISSING[0]: {"record_week_count": 3},
            MISSING[1]: {"record_week_count": 3},
            INCOME_MISSING: {"record_week_count": 4, "income_valid_week_count": 3},
        }},
    }}


class CategoryDisclosureBuilderTests(unittest.TestCase):
    def emphasized_texts(self, value):
        root = ET.fromstring("<root>" + BUILDER.li(value) + "</root>")
        return ["".join(node.itertext()) for node in root.findall('.//b/span[@text-color="red"]')]

    def test_latest_category_absence_and_recent_observed_weeks_are_explicit(self):
        source = source_metadata()
        original = copy.deepcopy(source)
        result = BUILDER.category_disclosures(source)
        self.assertEqual(source, original)
        self.assertIn("2026-10-12未取得Customization & Ringtones、Browsers & Search Engines记录", result["scope"])
        self.assertIn("历史记录仍保留", result["scope"])
        self.assertIn("缺失不补零", result["scope"])
        self.assertIn("不延用旧周", result["scope"])
        for category in MISSING:
            self.assertIn(f"{category}最近4周窗口中仅3个周表有记录", result["recent"])
        self.assertNotIn(INCOME_MISSING, result["recent"])
        self.assertIn("样本构成不同", result["trend"])
        self.assertIn("不能单独归因为市场变化", result["trend"])
        self.assertEqual(self.emphasized_texts(result["scope"]), [BUILDER.translate_category_text(value) for value in ["2026-10-12未取得Customization & Ringtones、Browsers & Search Engines记录"]])
        self.assertEqual(self.emphasized_texts(result["trend"]), [BUILDER.translate_category_text(value) for value in [
            "各周实际纳入品类的样本构成不同，缺失周不宜与7类完整周直接比较，不能单独归因为市场变化"
        ]])
        self.assertEqual(self.emphasized_texts(result["recent"]), [BUILDER.translate_category_text(value) for value in [
            "Customization & Ringtones最近4周窗口中仅3个周表有记录",
            "Browsers & Search Engines最近4周窗口中仅3个周表有记录"
        ]])
        self.assertNotIn("&lt;b&gt;", BUILDER.li(result["scope"]))

    def test_each_historical_missing_week_is_identified(self):
        source = source_metadata()
        source["category_completeness"]["weekly"][0]["missing_categories"] = [INCOME_MISSING]
        result = BUILDER.category_disclosures(source)
        self.assertIn(f"2026-10-05未取得{INCOME_MISSING}记录", result["scope"])
        self.assertIn("2026-10-12未取得Customization & Ringtones、Browsers & Search Engines记录", result["scope"])
        self.assertEqual(self.emphasized_texts(result["scope"]), [BUILDER.translate_category_text(value) for value in [
            f"2026-10-05未取得{INCOME_MISSING}记录",
            "2026-10-12未取得Customization & Ringtones、Browsers & Search Engines记录"
        ]])

    def test_one_or_three_missing_categories_are_not_described_as_two(self):
        for categories in ([MISSING[0]], [MISSING[0], MISSING[1], INCOME_MISSING]):
            with self.subTest(categories=categories):
                source = source_metadata()
                source["category_completeness"]["weekly"][1]["missing_categories"] = categories
                scope = BUILDER.category_disclosures(source)["scope"]
                self.assertEqual(self.emphasized_texts(scope), [BUILDER.translate_category_text(value) for value in [f"2026-10-12未取得{'、'.join(categories)}记录"]])
                self.assertNotIn("两品类", scope)

    def test_historical_absence_does_not_claim_current_or_future_absence(self):
        source = source_metadata()
        weekly = source["category_completeness"]["weekly"]
        weekly[0]["missing_categories"] = [MISSING[0]]
        weekly[1]["missing_categories"] = []
        source["category_completeness"]["latest_week"] = weekly[1]
        scope = BUILDER.category_disclosures(source)["scope"]
        self.assertEqual(self.emphasized_texts(scope), [BUILDER.translate_category_text(value) for value in [f"2026-10-05未取得{MISSING[0]}记录"]])
        for unsupported_claim in ("2026-10-12未取得", "本次采集", "未来", "将缺失"):
            self.assertNotIn(unsupported_claim, scope)

    def test_rich_only_unescapes_exact_supported_style_tokens(self):
        allowed = '<b><span text-color="red">限制说明</span></b>'
        self.assertEqual(BUILDER.rich(allowed), allowed)
        for unsupported in ('<span text-color="blue">', '<span text-color="red" onclick="run()">',
                            '<b onclick="run()">', '<script>', '<strong>'):
            with self.subTest(token=unsupported):
                self.assertEqual(BUILDER.rich(unsupported), BUILDER.esc(unsupported))

    def test_no_observed_week_shortfall_has_no_empty_emphasis(self):
        source = source_metadata()
        for coverage in source["category_completeness"]["recent_four_weeks"]["categories"].values():
            coverage["record_week_count"] = 4
        self.assertEqual(BUILDER.category_disclosures(source)["recent"], "")

    def test_complete_source_does_not_claim_missing_categories(self):
        source = source_metadata()
        source["category_completeness"]["weekly"][1]["missing_categories"] = []
        self.assertEqual(BUILDER.category_disclosures(source), {"scope": "", "trend": "", "recent": ""})
        self.assertEqual(BUILDER.category_disclosures({}), {"scope": "", "trend": "", "recent": ""})


class DecisionColumnAlignmentTests(unittest.TestCase):
    HEADERS = ["品类", "IAA规模层", "IAP观察层", "收入数据覆盖率", "近期信号"]
    WIDTHS = [218, 109, 132, 140, 221]

    def decision_table(self, directional=True):
        layer = "US+T1（方向性）" if directional else "US+T1"
        signal = f"下载侧T2+T3为76.7%<br/>收入侧{layer}为64.9%<br/>收入数据覆盖率为48.0%"
        rows = [["PDF编辑与电子签名", "T2/T3", layer, "48.0%", signal] for _ in range(7)]
        with patch.object(BUILDER, "allocate_table_widths", return_value=(self.WIDTHS[:], [0] * 5)):
            return BUILDER.table(self.HEADERS, rows)

    def test_directional_body_columns_align_left_without_width_or_content_changes(self):
        root = ET.fromstring(self.decision_table())
        self.assertEqual([int(col.attrib["width"]) for col in root.findall("./colgroup/col")], self.WIDTHS)
        self.assertEqual([p.attrib["align"] for p in root.findall("./thead/tr/th/p")], ["center"] * 5)
        for row in root.findall("./tbody/tr"):
            paragraphs = row.findall("./td/p")
            self.assertEqual([p.attrib["align"] for p in paragraphs], ["center", "center", "left", "center", "left"])
            self.assertEqual("".join(paragraphs[2].itertext()), "US+T1（方向性）")
            self.assertEqual(len(paragraphs[4].findall("br")), 2)

    def test_explicit_short_signal_lines_do_not_force_left_alignment(self):
        root = ET.fromstring(self.decision_table(directional=False))
        for row in root.findall("./tbody/tr"):
            self.assertEqual([p.attrib["align"] for p in row.findall("./td/p")], ["center"] * 5)

    def test_table_validator_rejects_old_centering_and_accepts_fixed_columns(self):
        contracts = [
            (["主分层", "下载侧全历史", "下载侧最近4周", "收入侧全历史", "收入侧最近4周", "分组角色"], 4),
            (["指标", "全历史", "前4周", "最近4周", "近期变化", "近期特征"], 3),
            (self.HEADERS, 7),
            (["品类", "IAA核心分组", "下载侧重点国家", "全历史/最近4周"], 7),
            (["分组/观察组", "重点国家", "下载侧全历史", "下载侧最近4周", "收入全/近4周", "观察结论"], 7),
        ]
        tables = []
        for index, (headers, count) in enumerate(contracts):
            if index == 2:
                tables.append(self.decision_table())
            else:
                row = ["说明"] * len(headers)
                if index == 1:
                    row[4] = "+1.0%"
                tables.append(BUILDER.table(headers, [row[:] for _ in range(count)]))
        wrapper = "<h1>示例</h1>" * 7 + "<callout/>" * 10 + "<whiteboard/>" * 5
        powershell = r"C:\Users\cy\AppData\Local\Microsoft\WindowsApps\pwsh.exe"
        validator = SCRIPT.with_name("verify-report-table-layout.ps1")
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "decision-table-fixture.xml"
            for old_centering in (True, False):
                root = ET.fromstring("<root>" + wrapper + "".join(tables) + "</root>")
                if old_centering:
                    for row in root.findall("./table")[2].findall("./tbody/tr"):
                        for column in (2, 4):
                            row.findall("./td/p")[column].set("align", "center")
                path.write_text("".join(ET.tostring(node, encoding="unicode") for node in root), encoding="utf-8")
                result = subprocess.run([powershell, "-NoProfile", "-File", str(validator), "-Content", str(path)], capture_output=True, encoding="utf-8", errors="replace")
                if old_centering:
                    self.assertNotEqual(result.returncode, 0)
                    self.assertIn("column 3 must be horizontally left", result.stdout)
                    self.assertIn("column 5 must be horizontally left", result.stdout)
                else:
                    self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                    self.assertIn("REPORT_TABLE_LAYOUT_CHECK: PASS", result.stdout)


if __name__ == "__main__":
    unittest.main()
