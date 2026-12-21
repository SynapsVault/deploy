#!/usr/bin/env python3
"""Validate PromQL queries used in Grafana dashboards against known metrics.

Reads metric names from a fixtures YAML file and scans dashboard JSON files
for PromQL expressions, failing if any query references an unknown metric.
"""

import argparse
import json
import re
import sys
from pathlib import Path

METRIC_RE = re.compile(r"\b([a-zA-Z_:][a-zA-Z0-9_:]*)\s*(?:\{|\[|\s|$)")

# PromQL keywords/functions that are not metric names.
NON_METRIC_TOKENS = {
    "by", "without", "on", "ignoring", "group_left", "group_right",
    "and", "or", "unless", "bool", "offset", "sum", "avg", "min",
    "max", "count", "rate", "irate", "increase", "histogram_quantile",
    "label_replace", "label_join", "vector", "scalar", "time", "topk",
    "bottomk", "quantile", "clamp", "clamp_min", "clamp_max", "abs",
    "ceil", "floor", "round", "delta", "idelta", "deriv", "predict_linear",
    "changes", "resets", "sort", "sort_desc", "absent", "absent_over_time",
    "avg_over_time", "min_over_time", "max_over_time", "sum_over_time",
    "count_over_time", "quantile_over_time", "stddev", "stdvar", "group",
    "count_values", "timestamp", "day_of_month", "day_of_week", "day_of_year",
    "days_in_month", "hour", "minute", "month", "year", "and", "or",
}


def load_fixtures(path: Path) -> set[str]:
    """Load metric names from a simple YAML list of `- name: <metric>` entries."""
    metrics: set[str] = set()
    for line in path.read_text().splitlines():
        stripped = line.strip()
        if stripped.startswith("- name:"):
            metrics.add(stripped.split(":", 1)[1].strip().strip('"\''))
        elif stripped.startswith("name:"):
            metrics.add(stripped.split(":", 1)[1].strip().strip('"\''))
    return metrics


def extract_metrics(expr: str) -> set[str]:
    found: set[str] = set()
    for match in METRIC_RE.finditer(expr):
        token = match.group(1)
        if token in NON_METRIC_TOKENS:
            continue
        if token.startswith("__"):
            continue
        found.add(token)
    return found


def iter_queries(obj):
    if isinstance(obj, dict):
        for key, value in obj.items():
            if key == "expr" and isinstance(value, str):
                yield value
            else:
                yield from iter_queries(value)
    elif isinstance(obj, list):
        for item in obj:
            yield from iter_queries(item)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--fixtures", required=True, type=Path)
    parser.add_argument("--dashboards", default="monitoring/dashboards", type=Path)
    args = parser.parse_args()

    known = load_fixtures(args.fixtures)
    if not known:
        print(f"No metrics found in fixtures: {args.fixtures}", file=sys.stderr)
        return 1

    failures: list[str] = []
    dashboard_files = sorted(args.dashboards.rglob("*.json"))
    if not dashboard_files:
        print(f"No dashboard JSON files found under {args.dashboards}", file=sys.stderr)
        return 1

    for dashboard in dashboard_files:
        data = json.loads(dashboard.read_text())
        for expr in iter_queries(data):
            for metric in extract_metrics(expr):
                if metric not in known:
                    failures.append(f"{dashboard}: unknown metric '{metric}' in query: {expr}")

    if failures:
        for failure in failures:
            print(failure, file=sys.stderr)
        return 1

    print(f"Validated {len(dashboard_files)} dashboard(s) against {len(known)} known metric(s).")
    return 0


if __name__ == "__main__":
    sys.exit(main())
