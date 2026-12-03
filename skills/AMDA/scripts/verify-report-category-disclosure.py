"""Read-only checks for category sample limitations in AMDA report prose."""

import argparse
import json
import re
import sys
import unicodedata
import xml.etree.ElementTree as ET
from pathlib import Path

from report_categories import display_category, new_series_boundary


MARKER = "REPORT_CATEGORY_DISCLOSURE"
NUMBER_WORDS = {0: "零", 1: "一", 2: "二两", 3: "三", 4: "四", 5: "五", 6: "六", 7: "七", 8: "八", 9: "九"}
EXCLUDED_NARRATIVE_TAGS = {"table", "whiteboard", "img", "image", "code", "pre"}
# Include Lark's observed canonical readback for an explicit red text span.
LARK_RED_TEXT_COLORS = {"red", "#f54a45", "rgb(245,74,69)", "rgb(247,105,100)", "rgb(216,57,49)"}


def text(node):
    return re.sub(r"\s+", "", unicodedata.normalize("NFKC", "".join(node.itertext()))).lower()


def name(node):
    return node.tag.rsplit("}", 1)[-1].lower()


def read_content(path):
    content = Path(path).read_text(encoding="utf-8-sig")
    if content.lstrip().startswith("{"):
        payload = json.loads(content)
        content = payload.get("data", {}).get("document", {}).get("content")
        if not isinstance(content, str) or not content.strip():
            raise ValueError("Document payload has no readable data.document.content")
    content = re.sub(r"^\s*<\?xml[^>]*\?>", "", content)
    return ET.fromstring("<root>" + content + "</root>")


def sections(root):
    result = []
    for node in root:
        if name(node) == "h1":
            result.append({"heading": text(node), "nodes": []})
        elif result:
            result[-1]["nodes"].append(node)
    return result


def narrative_nodes(nodes):
    """Exclude table/chart values: limitations must be readable report prose."""
    blocks = []

    def visit(node):
        tag = name(node)
        if tag in EXCLUDED_NARRATIVE_TAGS:
            return
        if tag == "p":
            if text(node):
                blocks.append(node)
            return
        if tag in {"li", "list-item", "callout", "blockquote"} and not any(name(child) == "p" for child in node.iter()):
            if text(node):
                blocks.append(node)
            return
        for child in node:
            visit(child)

    for node in nodes:
        visit(node)
    return blocks


def narrative_blocks(nodes):
    return [text(node) for node in narrative_nodes(nodes)]


def red_bold_narrative_fragments(nodes):
    """Keep only contiguous prose whose effective style is both red text and bold."""
    fragments = []
    for block in narrative_nodes(nodes):
        current = []

        def flush():
            if current:
                fragment = re.sub(r"\s+", "", unicodedata.normalize("NFKC", "".join(current))).lower()
                if fragment:
                    fragments.append(fragment)
                current.clear()

        def append(value, bold, red):
            if value and bold and red:
                current.append(value)
            elif value and value.strip():
                flush()

        def visit(node, bold=False, red=False):
            tag = name(node)
            if tag in EXCLUDED_NARRATIVE_TAGS:
                flush()
                return
            bold = bold or tag == "b"
            if tag == "span" and "text-color" in node.attrib:
                red = re.sub(r"\s+", "", node.attrib["text-color"]).lower() in LARK_RED_TEXT_COLORS
            append(node.text, bold, red)
            for child in node:
                visit(child, bold, red)
                append(child.tail, bold, red)

        visit(block)
        flush()
    return fragments


def section_blocks(document_sections, heading_pattern):
    blocks = []
    for section in document_sections:
        if re.search(heading_pattern, section["heading"]):
            blocks.extend(narrative_blocks(section["nodes"]))
    return blocks


def section_red_bold_fragments(document_sections, heading_pattern):
    fragments = []
    for section in document_sections:
        if re.search(heading_pattern, section["heading"]):
            fragments.extend(red_bold_narrative_fragments(section["nodes"]))
    return fragments


def date_pattern(value):
    if not re.fullmatch(r"\d{4}-\d{2}-\d{2}", value):
        raise ValueError("Completeness metadata contains an invalid date")
    year, month, day = value.split("-")
    return rf"(?<!\d)(?:{year}[-/]{month}[-/]{day}|{year}{month}{day}|{year}年0?{int(month)}月0?{int(day)}日)(?!\d)"


def number_pattern(value):
    if isinstance(value, bool) or not isinstance(value, int) or value < 0:
        raise ValueError("Completeness week counts must be non-negative integers")
    alternatives = [str(value)]
    if value in NUMBER_WORDS:
        alternatives.extend(NUMBER_WORDS[value])
    return "(?:" + "|".join(alternatives) + ")"



def category_present(block, category):
    variants = {category, display_category(category)}
    return any(re.sub(r"\s+", "", unicodedata.normalize("NFKC", value)).lower() in block for value in variants)

def has_pre_switch_boundary(block, metadata, week, category, scope_blocks):
    boundary = new_series_boundary(metadata)
    if not boundary or category not in boundary["labels"] or week["date"] >= boundary["date"]:
        return False
    if not all(any(category_present(value, label) for value in scope_blocks) for label in boundary["labels"]):
        return False
    return bool(
        re.search(date_pattern(boundary["date"]), block)
        and "休闲、超休闲沿用历史" in block
        and re.search(r"其余(?:五|5)类仅(?:纳入|使用|统计)", block)
        and "新标签记录" in block
        and "旧标签不并入" in block
        and "切换前缺失不补零" in block
        and "跨口径不直接比较" in block
    )

def has_missing_statement(block, date, category):
    missing = r"缺失(?!不|未|不能|不得|不应|不会)|暂缺|缺少|未取得|未采集|未纳入|未获取|未提供|未获得|未覆盖|(?:暂无|没有|无)(?:来源|新|当周|本周)?(?:记录|数据)"
    # Bind category and absence within a clause; a date may introduce the sentence.
    # An unrelated missing income field must not prove a missing category.
    return any(re.search(date_pattern(date), sentence)
               and any(category_present(clause, category) and re.search(missing, clause) for clause in re.split(r"[，,]", sentence))
               for sentence in re.split(r"[。;；]", block))


def has_no_zero_statement(block):
    return bool(re.search(r"(?:不|未|不得|不能|不应|不会).{0,24}(?:补零|填零|零值|零数据|零记录|为零|成零|作零|作为零|0)", block))


def has_denominator_statement(block):
    existing = r"(?:已有|现有|实际(?:纳入|取得|采集)?|已取得|已采集)(?:的|全部|所有|应用×周|应用.周|来源|样本)*记录"
    return bool(re.search(r"收入(?:数据)?覆盖率", block)
                and re.search(r"分母|基于|仅统计|仅以|仅按", block)
                and re.search(existing, block))


def has_comparability_statement(block):
    composition = r"(?:样本|品类).{0,18}(?:构成|组成|集合|范围|不同|变化|改变|覆盖)|(?:五|5)类.{0,24}(?:七|7)类|(?:七|7)类.{0,24}(?:五|5)类"
    limitation = r"(?:不能|不宜|不可|不得|不应|无法|不足以|不具).{0,32}(?:可比|比较|对比|归因|市场变化|市场增长|市场下滑|市场上升|市场下降)"
    return bool(re.search(composition, block) and re.search(limitation, block))


def has_observed_weeks(block, category, observed, expected):
    recent = rf"(?:最近|近期|近){number_pattern(expected)}(?:个)?周"
    actual = rf"(?<![0-9零一二两三四五六七八九十]){number_pattern(observed)}(?:个)?(?:有记录|有效|可用|实际|观测|观察)?(?:的)?周(?:表)?"
    evidence = r"有记录|有数据|有效|可用|观测|观察|周表|采集|样本"
    return any(re.search(recent, sentence)
               and any(category_present(clause, category) and re.search(actual, clause) and re.search(evidence, clause)
                       for clause in re.split(r"[，,]", sentence))
               for sentence in re.split(r"[。;；]", block))


def validate_disclosure(analysis, root):
    metadata = analysis.get("metadata") if isinstance(analysis, dict) else None
    completeness = metadata.get("category_completeness") if isinstance(metadata, dict) else None
    if not isinstance(completeness, dict):
        return ["Canonical analysis is missing metadata.category_completeness"]
    weekly = completeness.get("weekly")
    latest = completeness.get("latest_week")
    recent = completeness.get("recent_four_weeks")
    if not isinstance(weekly, list) or not weekly or not isinstance(latest, dict) or not isinstance(recent, dict):
        return ["Category completeness metadata is missing weekly/latest/recent-window fields"]
    if any(not isinstance(week, dict) or not isinstance(week.get("missing_categories"), list)
           or any(not isinstance(category, str) or not category for category in week["missing_categories"])
           for week in weekly):
        return ["Category completeness metadata has invalid weekly category lists"]
    missing_weeks = [week for week in weekly if week.get("missing_categories")]
    coverage_by_category = recent.get("categories")
    if not isinstance(coverage_by_category, dict) or not coverage_by_category:
        return ["Category completeness metadata has no recent category week counts"]
    if any(category not in coverage_by_category for week in missing_weeks for category in week["missing_categories"]):
        return ["Category completeness metadata omits week counts for an affected category"]
    if not missing_weeks and completeness.get("weekly_category_composition_stable", True):
        return []

    errors = []
    document_sections = sections(root)
    scope = section_blocks(document_sections, r"数据范围.*(?:口径|计算)")
    emphasized_scope = section_red_bold_fragments(document_sections, r"数据范围.*(?:口径|计算)")
    trend = section_blocks(document_sections, r"近期趋势|趋势.*可信|近期.*可信")
    category = section_blocks(document_sections, r"品类.*(?:分组|结构)")
    if not scope:
        errors.append("Data-scope section has no readable narrative disclosure")
    if not trend:
        errors.append("Trend section has no readable narrative disclosure")
    if not any(re.search(date_pattern(latest["date"]), block) for block in scope):
        errors.append(f"Data-scope prose must identify latest week {latest['date']}")
    for week in missing_weeks:
        for category_name in week["missing_categories"]:
            if not any((has_missing_statement(block, week["date"], category_name) or has_pre_switch_boundary(block, metadata, week, category_name, scope)) for block in scope):
                errors.append(f"Data-scope prose must bind {week['date']} and missing category {category_name}")
            if not any((has_missing_statement(fragment, week["date"], category_name) or has_pre_switch_boundary(fragment, metadata, week, category_name, scope)) for fragment in emphasized_scope):
                errors.append(f"Data-scope missing-category disclosure for {week['date']} and {category_name} must be red text and bold in the same fragment")
    if not any(has_no_zero_statement(block) for block in scope):
        errors.append("Data-scope prose must state that category absence is not filled or interpreted as zero")
    if not any(has_denominator_statement(block) for block in scope):
        errors.append("Data-scope prose must state income coverage uses existing application-week records as denominator")
    if not any(has_comparability_statement(block) for block in trend):
        errors.append("Trend prose must qualify changing sample/category composition and comparability or market attribution")
    expected = recent.get("week_count")
    number_pattern(expected)
    for category_name, coverage in coverage_by_category.items():
        if not isinstance(coverage, dict):
            raise ValueError("Invalid category week coverage metadata")
        observed = coverage.get("record_week_count")
        number_pattern(observed)
        if observed > expected:
            raise ValueError("Observed category week count exceeds window week count")
        if observed < expected and not any(has_observed_weeks(block, category_name, observed, expected) for block in category):
            errors.append(f"Category prose must bind {category_name} to {observed} observed record weeks in recent {expected}-week window")
    return errors


def main():
    if hasattr(sys.stdout, "reconfigure"):
        sys.stdout.reconfigure(encoding="utf-8")
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--analysis", required=True)
    parser.add_argument("--document", "--demo", dest="document", required=True)
    args = parser.parse_args()
    try:
        analysis = json.loads(Path(args.analysis).read_text(encoding="utf-8-sig"))
        errors = validate_disclosure(analysis, read_content(args.document))
    except (OSError, ValueError, KeyError, TypeError, AttributeError, ET.ParseError) as error:
        # Never include source content, resource URLs, or private file contents.
        errors = [f"Unreadable or invalid validation input ({type(error).__name__})"]
    if errors:
        print(f"{MARKER}: FAIL")
        for error in errors:
            print(f"- {error}")
        raise SystemExit(1)
    print(f"{MARKER}: PASS")


if __name__ == "__main__":
    main()
