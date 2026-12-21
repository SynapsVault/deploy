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
            yield from expressions(item)


def panels(obj):
    if isinstance(obj, dict):
        if "expr" in obj and "title" in obj:
            yield obj
        for value in obj.values():
            yield from panels(value)
    elif isinstance(obj, list):
        for item in obj:
            yield from panels(item)


def find_panel(title):
    for panel in panels(dashboard):
        if panel.get("title") == title:
            return panel
    raise AssertionError(f"Panel not found: {title}")


def panel_expr(title):
    panel = find_panel(title)
    exprs = list(expressions(panel))
    assert exprs, f"No expression found in panel: {title}"
    return exprs[0]


def run_promtool(input_series, promql_expr_test):
    with tempfile.NamedTemporaryFile(mode="w", suffix=".yml") as test:
        json.dump({"evaluation_interval": "1m", "tests": [
            {"interval": "1m", "input_series": input_series,
             "promql_expr_test": promql_expr_test}
        ]}, test)
        test.flush()
        subprocess.run(["promtool", "test", "rules", test.name], check=True)


def assert_value(expr, input_series, expected, eval_time="10m", labels="{}"):
    """Assert that expr evaluates to expected at eval_time."""
    run_promtool(input_series, [{
        "expr": expr,
        "eval_time": eval_time,
        "exp_samples": [{"labels": labels, "value": expected}],
    }])


def assert_no_samples(expr, input_series, eval_time="10m"):
    """Assert that expr produces no samples at eval_time."""
    run_promtool(input_series, [{
        "expr": expr,
        "eval_time": eval_time,
        "exp_samples": [],
    }])


queries = [{"expr": f"count({expr}) > bool 0", "eval_time": "10m",
            "exp_samples": [{"labels": "{}", "value": 1}]}
           for expr in expressions(dashboard)]
assert queries, "No dashboard queries found"
with tempfile.NamedTemporaryFile(mode="w", suffix=".yml") as test:
    json.dump({"evaluation_interval": "1m", "tests": [
        {"interval": "1m", "input_series": series, "promql_expr_test": queries}
    ]}, test)
    test.flush()
    subprocess.run(["promtool", "test", "rules", test.name], check=True)

# --- #349: percentage panels must preserve fractional denominators ---

error_rate_expr = panel_expr("Error Rate")
payment_success_expr = panel_expr("Payment Success Rate")

# Low-volume all-success payments: 0.1 payments/s, all successful -> 100%.
low_volume_all_success = [
    {"series": "synapsvault_payments_total{status=\"success\"}",
     "values": "0+6x10"},
    {"series": "synapsvault_payments_total{status=\"failed\"}",
     "values": "0+0x10"},
]
assert_value(payment_success_expr, low_volume_all_success, 100.0)

# Low-volume 50% HTTP error sample: 0.1 req/s, half 5xx -> 50%.
low_volume_half_errors = [
    {"series": "http_requests_total{job=\"backend\",status=\"500\"}",
     "values": "0+3x10"},
    {"series": "http_requests_total{job=\"backend\",status=\"200\"}",
     "values": "0+3x10"},
]
assert_value(error_rate_expr, low_volume_half_errors, 50.0)

# Idle traffic: no requests at all -> no samples (zero total handled explicitly).
idle_series = [
    {"series": "http_requests_total{job=\"backend\",status=\"200\"}",
     "values": "0x10"},
    {"series": "synapsvault_payments_total{status=\"success\"}",
     "values": "0x10"},
]
assert_no_samples(error_rate_expr, idle_series)
assert_no_samples(payment_success_expr, idle_series)

# --- #350: Deployment Version panel uses synapsvault_build_info ---

version_expr = panel_expr("Deployment Version")
version_fixture = [
    {"series": "synapsvault_build_info{version=\"1.2.3\"}",
     "values": "1x10"},
]
assert_value(version_expr, version_fixture, 1.0,
             labels='{version="1.2.3"}')

# --- #351: HTTP panels are scoped to the backend job ---

request_rate_expr = panel_expr("Request Rate")
latency_expr = panel_expr("Latency Percentiles")

backend_only = [
    {"series": "http_requests_total{job=\"backend\",status=\"200\"}",
     "values": "0+60x10"},
    {"series": "http_requests_total{job=\"backend\",status=\"500\"}",
     "values": "0+0x10"},
    {"series": "http_request_duration_seconds_bucket{job=\"backend\",le=\"0.1\"}",
     "values": "0+60x10"},
    {"series": "http_request_duration_seconds_bucket{job=\"backend\",le=\"+Inf\"}",
     "values": "0+60x10"},
]
with_second_job = backend_only + [
    {"series": "http_requests_total{job=\"other\",status=\"200\"}",
     "values": "0+600x10"},
    {"series": "http_requests_total{job=\"other\",status=\"500\"}",
     "values": "0+600x10"},
    {"series": "http_request_duration_seconds_bucket{job=\"other\",le=\"0.1\"}",
     "values": "0+600x10"},
    {"series": "http_request_duration_seconds_bucket{job=\"other\",le=\"+Inf\"}",
     "values": "0+600x10"},
]

for expr in (request_rate_expr, error_rate_expr, latency_expr):
    assert_value(expr, backend_only, 1.0)
    assert_value(expr, with_second_job, 1.0)
