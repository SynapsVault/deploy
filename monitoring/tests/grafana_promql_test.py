"""Require every dashboard expression to produce samples on representative data."""
import json
from pathlib import Path
import subprocess
import sys
import tempfile

dashboard = json.loads(Path(sys.argv[1]).read_text())
series = json.loads(Path(sys.argv[2]).read_text())


def expressions(obj):
    if isinstance(obj, dict):
        if "expr" in obj:
            yield obj["expr"]
        for value in obj.values():
            yield from expressions(value)
    elif isinstance(obj, list):
        for item in obj:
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