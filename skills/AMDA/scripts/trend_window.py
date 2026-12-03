"""Select the approved date range for the trend chart without changing analysis."""

from datetime import date, timedelta

TREND_START = date(2026, 10, 26)
TREND_KEYS = ("downloadT3", "incomeUSPlusT1", "coverage")


def parse_week(value):
    return date.fromisoformat(str(value).replace("/", "-"))


def format_tick_dates(dates):
    """Include years whenever the selected chart spans more than one year."""
    pattern = "%Y/%m/%d" if len({week.year for week in dates}) > 1 else "%m/%d"
    return [week.strftime(pattern) for week in dates]


def select_trend_window(trend):
    dates = [parse_week(value) for value in trend["dates"]]
    if any(first >= second for first, second in zip(dates, dates[1:])):
        raise ValueError("Trend dates must be unique and strictly increasing")
    for key in TREND_KEYS:
        if len(trend[key]) != len(dates):
            raise ValueError(f"Trend {key} length must match dates")
    if TREND_START not in dates:
        raise ValueError(f"Trend start week {TREND_START.isoformat()} is missing")
    first = dates.index(TREND_START)
    if len(dates) - first < 2:
        raise ValueError("Trend chart requires at least two observed weeks from the start date")
    if any(second - first != timedelta(days=7) for first, second in zip(dates[first:], dates[first + 1:])):
        raise ValueError("Trend chart has missing or irregular weeks after the start date")
    return dates[first:], {key: trend[key][first:] for key in TREND_KEYS}
